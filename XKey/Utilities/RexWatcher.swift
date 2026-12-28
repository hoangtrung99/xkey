//
//  RexWatcher.swift
//  XKey
//
//  Follows the tabs of every session on one Rex server. The connection stays open
//  and Rex pushes each change, because opening one to another machine takes over a second.
//

import Foundation

/// Not thread safe: use it on the queue it was made with.
final class RexWatcher {
    struct Pane: Equatable {
        let pid: pid_t
        /// Names of the program in the foreground.
        let programs: [String]
        /// Apps that reported a status to Rex. Also reaches Rex through ssh.
        let apps: [String]
        /// The title its program set.
        let title: String
    }

    struct Tab: Equatable {
        let id: String
        let label: String
        /// Its focused pane.
        let pane: String

        var isUnlabelled: Bool { label == "Window " + id.suffix(8) }
    }

    struct Session: Equatable {
        let label: String
        let activeTab: String
        let tabs: [Tab]

        /// The tab the app shows, or nil when that is unclear. `activeTab` alone does not
        /// tell: scripts move it without moving the app, and the app moves it only once the
        /// user types. The window title, "<tab> - <session>", changes with the tab.
        func shownTab(windowTitle: String?, panes: [String: Pane]) -> Tab? {
            let active = tabs.first { $0.id == activeTab }
            guard let windowTitle else { return active }
            // Agents animate a sign in front of their title, which reaches xKey late.
            let steadyTitle = windowTitle.replacingOccurrences(of: "^[^\\x00-\\x7F]+ ", with: "", options: .regularExpression)
            let named = tabs.filter { tab in
                guard tab.isUnlabelled else { return windowTitle == "\(tab.label) - \(label)" }
                // Rex names it after the title its program set, else "<program> <directory>".
                guard let pane = panes[tab.pane] else { return false }
                return steadyTitle == "\(pane.title) - \(label)"
                    || pane.programs.contains { windowTitle.lowercased().hasPrefix($0 + " ") }
            }
            // No match: the title has just changed, or Rex has another name for the program.
            if let active, named.contains(active) || (named.isEmpty && active.isUnlabelled) { return active }
            // Any of several tabs will do when they run the same program.
            let running = named.map { [panes[$0.pane]?.programs, panes[$0.pane]?.apps] }
            return running.allSatisfy { $0 == running[0] } ? named.first : nil
        }
    }

    /// By session ID and pane ID. While disconnected, the last known state.
    private(set) var sessions: [String: Session] = [:]
    private(set) var panes: [String: Pane] = [:]

    private(set) var isConnected = false

    private let host: String?
    private let queue: DispatchQueue
    private let onChange: () -> Void
    private var process: Process?
    private var unread = Data()
    private var lastOutput: TimeInterval = 0
    private var retryAt: TimeInterval = 0
    private var retryDelay: TimeInterval = 2

    /// - Parameter host: a label from `rex hosts`; nil for this Mac's own server.
    init(host: String?, queue: DispatchQueue, onChange: @escaping () -> Void) {
        self.host = host
        self.queue = queue
        self.onChange = onChange
    }

    deinit { process?.terminate() }

    /// Starts the connection, or replaces one that went silent. Call about once a second.
    func keepRunning() {
        // Uptime stands still during sleep, so waking up does not look like silence.
        let now = ProcessInfo.processInfo.systemUptime
        if let process {
            if now - lastOutput > 30 { process.terminate() }
        } else if now >= retryAt {
            start(now)
        }
    }

    private func start(_ now: TimeInterval) {
        let process = Process()
        process.executableURL = Self.executable
        process.arguments = (host.map { ["-S", $0] } ?? []) + ["--autostart=false", "do", "--all", "-e", Self.script]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self, queue] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                try? handle.close()
            }
            queue.async { data.isEmpty ? self?.ended() : self?.received(data) }
        }
        lastOutput = now
        guard (try? process.run()) != nil else {
            output.fileHandleForReading.readabilityHandler = nil
            ended()
            return
        }
        self.process = process
    }

    private func ended() {
        process = nil
        isConnected = false
        unread = Data()
        retryAt = ProcessInfo.processInfo.systemUptime + retryDelay
        retryDelay = min(retryDelay * 2, 10)
        onChange()
    }

    private func received(_ data: Data) {
        lastOutput = ProcessInfo.processInfo.systemUptime
        isConnected = true
        retryDelay = 2
        unread += data
        let old = (sessions, panes)
        while let end = unread.firstIndex(of: UInt8(ascii: "\n")) {
            switch Self.parse(String(decoding: unread[..<end], as: UTF8.self)) {
            case .session(let id, let session): sessions[id] = session
            case .pane(let id, let pane): panes[id] = pane
            case nil: break
            }
            unread = Data(unread[(end + 1)...])
        }
        if (sessions, panes) != old { onChange() }
    }

    enum Line: Equatable {
        case session(String, Session)
        case pane(String, Pane)
    }

    /// - Parameter line: fields with a tab between them, as `script` prints them. An empty
    ///   line only shows that the server is alive.
    static func parse(_ line: String) -> Line? {
        let fields = line.components(separatedBy: "\t")
        func names(_ field: String) -> [String] { field.lowercased().split(separator: ",").map(String.init) }
        if fields[0] == "pane", fields.count == 6 {
            return .pane(fields[1], Pane(pid: pid_t(fields[2]) ?? 0, programs: names(fields[3]), apps: names(fields[4]),
                                         title: fields[5]))
        }
        if fields[0] == "session", fields.count >= 4, fields.count % 3 == 1 {
            let tabs = stride(from: 4, to: fields.count, by: 3).map {
                Tab(id: fields[$0], label: fields[$0 + 1], pane: fields[$0 + 2])
            }
            return .session(fields[1], Session(label: fields[2], activeTab: fields[3], tabs: tabs))
        }
        return nil
    }

    static let executable = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
    )

    /// Prints a "session" line for the tabs of a session, and a "pane" line for the focused
    /// pane of each tab. Every tab is known beforehand, so switching to one needs no
    /// question back to a distant server.
    private static let script = """
    local T = "com.superlogical.terminal"
    local views, programs, apps, titles, last = {}, {}, {}, {}, {}

    local function clean(text) return (tostring(text or ""):gsub("%c", " ")) end
    local function name(path) return (clean(path):match("([^/]+)$") or ""):gsub(",", "") end

    local function emit(key, fields)
      local line = table.concat(fields, "\\t")
      if line ~= last[key] then
        last[key] = line
        print(line)
      end
    end

    local function call(method, session, block)
      local ok, result = pcall(rex.block.call, T, method, { session_id = session, block_id = block })
      return ok and result or nil
    end

    local function reportPane(session, block)
      if programs[block] == nil then
        local process = call("process", session, block)
        programs[block] = process and process.foreground or false
      end
      if not apps[block] then
        local status = call("program_status", session, block)
        apps[block] = {}
        for _, r in ipairs(status and status.records or {}) do apps[block][r.id or ""] = r.effective_app or r.app end
      end
      titles[block] = titles[block] or call("title", session, block) or {}
      local program, reported = programs[block] or {}, {}
      -- Rex does not show a title that an earlier program left behind.
      local owner = titles[block].owner or {}
      local title = owner.pid == program.pid and owner.name == program.name and titles[block].title or ""
      for _, app in pairs(apps[block]) do reported[#reported + 1] = name(app) end
      table.sort(reported)
      emit(block, {
        "pane", block, tostring(program.pid or 0),
        name(program.argv0) .. "," .. name(program.invoked_path) .. "," .. name(program.script),
        table.concat(reported, ","), (clean(title):gsub("^[\\128-\\255]+ ", ""))
      })
    end

    local function reportSession(session, active)
      local view = views[session]
      local fields = { "session", session, clean(view.label), active or view.active_window_id or "" }
      for _, w in ipairs(view.windows or {}) do
        fields[#fields + 1] = w.window_id
        fields[#fields + 1] = clean(w.label)
        fields[#fields + 1] = w.focused_block_id or ""
      end
      emit(session, fields)
    end

    local function load(session)
      if not views[session] then rex.session.attach({ session_id = session }) end
      local view = rex.session.view({ session_id = session })
      if not view then return end
      views[session] = view
      reportSession(session)
      local blocks = {}
      for _, w in ipairs(view.windows or {}) do
        if w.focused_block_id then
          table.insert(blocks, w.window_id == view.active_window_id and 1 or #blocks + 1, w.focused_block_id)
        end
      end
      for _, block in ipairs(blocks) do reportPane(session, block) end
    end

    rex.on("session_view_changed", function(ctx, ev)
      local view = views[ctx.session_id]
      if not view or ev.revision > view.revision then load(ctx.session_id) else reportSession(ctx.session_id) end
    end)
    rex.on("active_window_changed", function(ctx, ev)
      if views[ctx.session_id] then reportSession(ctx.session_id, ev.window_id) end
    end)
    rex.on("terminal.process_changed", function(ctx, ev)
      programs[ctx.block_id] = ev.foreground or false
      if not views[ctx.session_id] then load(ctx.session_id) end
      reportPane(ctx.session_id, ctx.block_id)
    end)
    rex.on("terminal.title_changed", function(ctx, ev)
      titles[ctx.block_id] = { title = ev.title, owner = ev.owner }
      reportPane(ctx.session_id, ctx.block_id)
    end)
    rex.on("terminal.program_status_changed", function(ctx, ev)
      local known, record = apps[ctx.block_id], ev.record
      if known and record then
        known[ev.id or record.id or ""] = record.effective_app or record.app
        reportPane(ctx.session_id, ctx.block_id)
      end
    end)
    rex.on("terminal.program_status_removed", function(ctx, ev)
      local known = apps[ctx.block_id]
      if known then
        for _, id in ipairs(ev.ids or {}) do known[id] = nil end
        reportPane(ctx.session_id, ctx.block_id)
      end
    end)
    rex.on("block_closed", function(_, ev)
      programs[ev.block_id], apps[ev.block_id], titles[ev.block_id], last[ev.block_id] = nil, nil, nil, nil
    end)
    rex.every(10, function()
      local ok, sessions = pcall(rex.call, "session.list")
      if ok and sessions then print("") end
    end)

    local sessions = rex.call("session.list")
    for _, s in ipairs(sessions and sessions.sessions or {}) do load(s.session_id) end
    """
}
