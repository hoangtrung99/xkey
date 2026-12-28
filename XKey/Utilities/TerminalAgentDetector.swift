//
//  TerminalAgentDetector.swift
//  XKey
//
//  Tells whether the focused terminal pane runs an AI coding agent. A window title cannot
//  answer that: agents title their tab after the conversation, and users name tabs.
//  Rex is asked for its session; Terminal, iTerm2 and Ghostty for the device of their
//  focused pane. In any other terminal, and when the user refuses that access, the device
//  that reads the keys gives the pane away (see TerminalTTY).
//

import AppKit

final class TerminalAgentDetector {
    static let rex = "com.superlogical.rex"

    /// Names an agent goes by: its command, or the app name it reports to Rex.
    private static let agents: Set<String> = [
        "claude", "claude-code", "codex", "omp", "pi", "opencode", "grok", "gemini",
        "agy", "antigravity", "amp", "droid", "cursor-agent", "kimi", "kimi-code",
        "copilot", "crush", "vibe", "agent"
    ]
    /// They read the keys and pass them on to a device of their own.
    private static let multiplexers: Set<String> = ["tmux", "screen", "zellij", "script"]
    /// What they run is out of sight: on another machine or in a container.
    private static let remoteShells: Set<String> = [
        "ssh", "mosh-client", "et", "session-manager-plugin", "docker", "podman", "kubectl"
    ]

    /// nil when no listed terminal is in front. Main thread only.
    private(set) var pane: TerminalPane?

    /// The program in the focused pane; nil until the first look at the front terminal.
    private var program: String?
    /// Stands for the program in a pane that cannot be told from others.
    private static let unseen = ""
    /// What the user set, by program: it lasts as long as that program runs in its pane.
    private var choices: [String: Bool] = [:]
    var userChoice: Bool? { program.flatMap { choices[$0] } }

    private let onChange: () -> Void
    private var terminal: String?
    private var keyMonitor: Any?

    // Everything below is used on `queue` only.
    private let queue = DispatchQueue(label: "com.codetay.XKey.terminalAgent", qos: .userInitiated)
    private var front: String?
    private var windowTitle: String?
    /// The device the terminal itself reported.
    private var reported: [String: dev_t] = [:]
    /// The device of the focused pane; inside tmux it differs from the reported one.
    private var focused: [String: dev_t] = [:]
    /// By device of a tmux client: the pane inside it that last had the focus.
    private var inner: [dev_t: dev_t] = [:]
    private var pendingKey: TimeInterval?
    private var ticks: DispatchSourceTimer?
    private var rexSession: (host: String, id: String)?
    /// Labels of the other machines in Rex, by host ID.
    private var rexHosts: [String: String] = [:]
    /// By host label; "" is this Mac.
    private var watchers: [String: RexWatcher] = [:]
    private var watchersExpiry: DispatchWorkItem?
    private var isAsking = false
    private var askAgain = false

    /// Asking a terminal can block until the timeout, which must not hold up `queue`.
    private let questions = DispatchQueue(label: "com.codetay.XKey.terminalAgent.questions", qos: .userInitiated)

    /// - Parameter onChange: called on the main thread when `pane` changes while the same
    ///   terminal stays in front.
    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    /// Call on every app, focus, title or click change.
    /// - Parameters:
    ///   - terminal: bundle ID of the front app if it is a listed terminal.
    ///   - windowTitle: title of its front window.
    func contextChanged(terminal: String?, windowTitle: String?) {
        if terminal != self.terminal {
            self.terminal = terminal
            pane = terminal == nil ? nil : .unknown
            program = nil
            choices[Self.unseen] = nil
            updateKeyMonitor()
        }
        queue.async { [weak self] in
            self?.windowTitle = windowTitle
            self?.focusChanged(terminal)
        }
    }

    /// - Returns: false when the pane is not known yet.
    func choose(_ vietnamese: Bool) -> Bool {
        guard let program else { return false }
        choices[program] = vietnamese
        return true
    }

    private func updateKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = terminal == nil ? nil : NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let age = ProcessInfo.processInfo.systemUptime - event.timestamp
            let time = Date().timeIntervalSince1970 - age
            self?.keyPressed(at: time)
        }
    }

    // MARK: - Verdict

    /// - Parameters:
    ///   - programs: names of what runs in the foreground of the pane.
    ///   - apps: apps that reported a status to Rex. A report outlives its app, so it
    ///     counts only where the program itself is out of sight.
    static func verdict(programs: [String], apps: [String] = []) -> TerminalPane {
        if programs.contains(where: agents.contains) { return .agent }
        if programs.contains(where: { remoteShells.contains($0) || multiplexers.contains($0) }) {
            return apps.contains(where: agents.contains) ? .agent : .unknown
        }
        return programs.isEmpty ? .unknown : .other
    }

    /// - Returns: the verdict on the focused pane, and what tells its program from any other.
    private func look() -> (pane: TerminalPane, program: String) {
        guard let front else { return (.unknown, Self.unseen) }
        guard front == Self.rex else { return focused[front].map { look(at: $0) } ?? (.unknown, Self.unseen) }
        guard let rexSession, let label = rexHosts[rexSession.host] else { return (.unknown, Self.unseen) }
        let watcher = watchers[label] ?? RexWatcher(host: label.isEmpty ? nil : label, queue: queue) { [weak self] in
            self?.update()
        }
        watchers[label] = watcher
        watcher.keepRunning()
        let tab = watcher.sessions[rexSession.id]?.shownTab(windowTitle: windowTitle, panes: watcher.panes)
        guard let tab, let pane = watcher.panes[tab.pane] else {
            // Once, so that the keys can still show the pane.
            if reported[front] != nil {
                reported[front] = nil
                focused[front] = nil
            }
            guard label.isEmpty, let device = focused[front] else { return (.unknown, Self.unseen) }
            return look(at: device)
        }

        guard label.isEmpty, let device = TerminalTTY.device(of: pane.pid) else {
            // Rex may not know the script behind an interpreter.
            let isHidden = pane.programs.allSatisfy(TerminalTTY.interpreters.contains)
            return (isHidden ? .unknown : Self.verdict(programs: pane.programs, apps: pane.apps), "\(tab.pane) \(pane.pid)")
        }
        // Only news from Rex counts: the keys may have shown since that another pane has the focus.
        if device != reported[front] { terminalReported(device, in: front) }
        return look(at: focused[front] ?? device, apps: pane.apps)
    }

    private func look(at device: dev_t, apps: [String] = []) -> (pane: TerminalPane, program: String) {
        (Self.verdict(programs: TerminalTTY.foregroundPrograms(of: device), apps: apps),
         "\(device) \(TerminalTTY.foregroundJob(of: device) ?? 0)")
    }

    private func update() {
        guard let front else { return }
        let (pane, id) = look()
        // The verdict is part of it: behind ssh, the program changes and its ID does not.
        let program = id == Self.unseen ? id : "\(front) \(id) \(pane)"
        DispatchQueue.main.async { [weak self] in
            guard let self, self.terminal == front else { return }
            let old = (self.pane, self.userChoice)
            // The pane has come into sight: the choice made before was for it.
            if self.program == Self.unseen, program != Self.unseen,
               let choice = self.choices.removeValue(forKey: Self.unseen) { self.choices[program] = choice }
            self.pane = pane
            self.program = program
            if (self.pane, self.userChoice) != old { self.onChange() }
        }
    }

    // MARK: - Following the focus

    private func focusChanged(_ terminal: String?) {
        if terminal != front {
            front = terminal
            pendingKey = nil
            updateTicks()
        }
        guard let terminal else { return }
        TerminalTTY.settleReads()
        update()
        ask(terminal)
    }

    /// A program can start or end without a change of title or focus.
    private func updateTicks() {
        ticks?.cancel()
        ticks = nil
        watchersExpiry?.cancel()
        guard front != nil else {
            // Reconnecting is slow, so a short visit to another app keeps the connections.
            let expiry = DispatchWorkItem { [weak self] in self?.watchers = [:] }
            watchersExpiry = expiry
            queue.asyncAfter(deadline: .now() + 600, execute: expiry)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            TerminalTTY.settleReads()
            self?.update()
        }
        timer.resume()
        ticks = timer
    }

    func keyPressed(at time: TimeInterval) {
        queue.async { [weak self] in
            guard let self, let front = self.front, self.pendingKey == nil else { return }
            self.pendingKey = time
            // The first look may see only a pane that a script types into.
            let current = self.focused[front]
            // Most programs read a key at once; the second look is for a busy one.
            for delay in [0.03, 0.15] {
                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.pendingKey == time else { return }
                    if delay == 0.15 { self.pendingKey = nil }
                    self.followReads(since: time, in: front, current: current)
                }
            }
        }
    }

    private func followReads(since time: TimeInterval, in terminal: String, current: dev_t?) {
        guard terminal == front else { return }
        // Keys typed into a session on another machine are read there.
        if terminal == Self.rex, rexSession.map({ rexHosts[$0.host] }) != "" { return }
        focused[terminal] = TerminalTTY.focused(
            current: current,
            reads: TerminalTTY.reads(since: time),
            isMultiplexer: isMultiplexer
        )
        if let client = reported[terminal], isMultiplexer(client) { inner[client] = focused[terminal] }
        update()
    }

    private func terminalReported(_ device: dev_t, in terminal: String) {
        // The terminal sees only tmux, not the pane inside it.
        focused[terminal] = isMultiplexer(device) ? inner[device] ?? device : device
        // News from the terminal is newer than what a key pressed before it can show.
        if device != reported[terminal] { pendingKey = nil }
        reported[terminal] = device
    }

    private func isMultiplexer(_ device: dev_t) -> Bool {
        TerminalTTY.foregroundPrograms(of: device).contains(where: Self.multiplexers.contains)
    }

    // MARK: - Asking the terminal

    /// AppleScript path to the focused terminal's `tty`, outermost object first.
    private static let ttyProperties: [String: [String]] = [
        "com.mitchellh.ghostty": ["GFWn", "GWsT", "GTfT", "Gtty"],
        "com.googlecode.iterm2": ["Crwn", "Wcsn", "Stty"],
        "com.apple.Terminal": ["tcnt", "ttty"]
    ]

    private func ask(_ terminal: String) {
        guard terminal == Self.rex || Self.ttyProperties[terminal] != nil else { return }
        // Agents animate their title, and each frame of it is a context change.
        guard !isAsking else {
            askAgain = true
            return
        }
        isAsking = true
        // A host that does not answer may have a new label.
        let knownHosts = rexHosts.filter { watchers[$0.value]?.isConnected == true }
        questions.async { [weak self] in
            let device = terminal == Self.rex ? nil : Self.focusedDevice(of: terminal)
            let session = terminal == Self.rex ? Self.currentRexSession(knownHosts: knownHosts) : nil
            self?.queue.async {
                guard let self else { return }
                self.isAsking = false
                if let device { self.terminalReported(device, in: terminal) }
                if let session {
                    self.rexHosts[session.host] = session.label
                    self.rexSession = (session.host, session.id)
                }
                self.update()
                if self.askAgain {
                    self.askAgain = false
                    if let front = self.front { self.ask(front) }
                }
            }
        }
    }

    private static func focusedDevice(of terminal: String) -> dev_t? {
        var object = terminal == "com.apple.Terminal" ? firstWindow : .null()
        for code in ttyProperties[terminal] ?? [] { object = property(code, of: object) }
        return get(object, from: terminal)?.stringValue.flatMap(TerminalTTY.device(path:))
    }

    private static func currentRexSession(knownHosts: [String: String]) -> (host: String, label: String, id: String)? {
        // The answer names the session "<host ID>/session:<ID>".
        let session = get(property("RxCS", of: .null()), from: rex)
        let parts = session?.forKeyword(AEKeyword(keyAEKeyData))?.stringValue?.split(separator: "/").map(String.init)
        guard let parts, parts.count == 2 else { return nil }
        let host = parts[0].lowercased()
        // Rex lists only the other machines, so a host it does not list is this Mac.
        guard let label = knownHosts[host] ?? otherRexHosts().map({ $0[host] ?? "" }) else { return nil }
        return (host, label, parts[1])
    }

    /// Labels by host ID; nil when the list cannot be read.
    private static func otherRexHosts() -> [String: String]? {
        struct List: Decodable {
            struct Entry: Decodable { let host: Host }
            struct Host: Decodable { let id: String; let label: String }
            let hosts: [Entry]
        }
        let process = Process()
        process.executableURL = RexWatcher.executable
        process.arguments = ["--autostart=false", "--timeout=2s", "hosts", "--json"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        defer { try? output.fileHandleForReading.close() }
        guard (try? process.run()) != nil,
              let list = try? JSONDecoder().decode(List.self, from: output.fileHandleForReading.readDataToEndOfFile())
        else { return nil }
        return Dictionary(list.hosts.map { entry in
            (entry.host.id.replacingOccurrences(of: "host:", with: "").lowercased(), entry.host.label)
        }, uniquingKeysWith: { first, _ in first })
    }

    private static let firstWindow = specifier(
        want: "cwin", form: OSType(formAbsolutePosition), key: NSAppleEventDescriptor(int32: 1), of: .null()
    )

    private static func property(_ code: String, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier(want: "prop", form: OSType(formPropertyID), key: NSAppleEventDescriptor(typeCode: fourCC(code)), of: container)
    }

    private static func specifier(want: String, form: OSType, key: NSAppleEventDescriptor,
                                  of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: fourCC(want)), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(key, forKeyword: AEKeyword(keyAEKeyData))
        return record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) ?? record
    }

    private static func fourCC(_ code: String) -> OSType {
        code.utf8.reduce(0) { $0 << 8 | OSType($1) }
    }

    /// nil when the app does not answer, or the user did not allow XKey to control it.
    private static func get(_ object: NSAppleEventDescriptor, from bundleIdentifier: String) -> NSAppleEventDescriptor? {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kAECoreSuite),
            eventID: AEEventID(kAEGetData),
            targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(object, forKeyword: AEKeyword(keyDirectObject))
        return (try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1))?
            .paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
    }
}
