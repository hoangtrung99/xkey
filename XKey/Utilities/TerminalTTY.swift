//
//  TerminalTTY.swift
//  XKey
//
//  Which terminal device receives the keys, and what runs on it. Works for any terminal
//  app: a program that reads a key updates the access time of its /dev/ttysNNN.
//

import Darwin
import Foundation

enum TerminalTTY {
    /// Devices read since `time`, oldest read first.
    static func reads(since time: TimeInterval) -> [dev_t] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names.filter { $0.hasPrefix("ttys") }
            .compactMap { name -> (device: dev_t, time: TimeInterval)? in
                var info = stat()
                guard stat("/dev/" + name, &info) == 0 else { return nil }
                let read = TimeInterval(info.st_atimespec.tv_sec) + TimeInterval(info.st_atimespec.tv_nsec) / 1e9
                return read >= time ? (info.st_rdev, read) : nil
            }
            .sorted { $0.time < $1.time }
            .map(\.device)
    }

    /// Some reads get the time of the next `stat` as their access time. Call this before keys
    /// arrive, or an old read passes for one of a key pressed after it.
    static func settleReads() { _ = reads(since: .infinity) }

    static func device(path: String) -> dev_t? {
        var info = stat()
        return stat(path, &info) == 0 ? info.st_rdev : nil
    }

    static func device(of pid: pid_t) -> dev_t? {
        processes([CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]).first?.kp_eproc.e_tdev
    }

    /// The pane that has the focus, given the devices read just now.
    static func focused(current: dev_t?, reads: [dev_t], isMultiplexer: (dev_t) -> Bool) -> dev_t? {
        // tmux reads each key first and passes it on, so the pane inside it is the answer.
        let panes = reads.filter { !isMultiplexer($0) }
        // Other panes read at the same time when a script types into them.
        if let current, panes.contains(current) { return current }
        // Nothing read yet: a busy program reads late, which is no reason to forget it.
        return panes.last ?? current ?? reads.last
    }

    /// Names of the programs in the foreground of `device`. All of the job counts, so an
    /// agent started through a wrapper such as `caffeinate` or `npx` is found too.
    static func foregroundPrograms(of device: dev_t) -> [String] {
        processes([CTL_KERN, KERN_PROC, KERN_PROC_TTY, device])
            .filter { $0.kp_eproc.e_pgid == $0.kp_eproc.e_tpgid }
            .flatMap { process -> [String] in
                let argv = arguments(of: process.kp_proc.p_pid)
                guard argv.isEmpty else { return names(argv: argv) }
                // Out of reach for a program of another user, such as `top`. What `sudo` and
                // `su` run may be out of sight too, so they count as unseen.
                let command = shortName(of: process)
                return ["sudo", "su"].contains(command) ? [] : names(argv: [command])
            }
    }

    private static func shortName(of process: kinfo_proc) -> String {
        withUnsafeBytes(of: process.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Process group of the job in the foreground of `device`.
    static func foregroundJob(of device: dev_t) -> pid_t? {
        processes([CTL_KERN, KERN_PROC, KERN_PROC_TTY, device]).first?.kp_eproc.e_tpgid
    }

    static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3"]

    /// The command's name, plus the script's when the command is an interpreter.
    static func names(argv: [String]) -> [String] {
        guard let command = argv.first.map(name) else { return [] }
        guard interpreters.contains(command) || command.hasPrefix("python3."),
              let script = argv.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return [command] }
        return [command, name(script)]
    }

    private static func name(_ path: String) -> String {
        (path as NSString).lastPathComponent.lowercased()
    }

    private static func processes(_ query: [Int32]) -> [kinfo_proc] {
        var query = query
        var size = 0
        guard sysctl(&query, UInt32(query.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        // Room for processes that start between the two calls.
        size += 8 * MemoryLayout<kinfo_proc>.stride
        var list = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        guard sysctl(&query, UInt32(query.count), &list, &size, nil, 0) == 0 else { return [] }
        return Array(list.prefix(size / MemoryLayout<kinfo_proc>.stride))
    }

    /// Empty for a process of another user.
    static func arguments(of pid: pid_t) -> [String] {
        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&query, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&query, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return [] }
        // Layout: argc, executable path, NUL padding, then each argument with a NUL.
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        let rest = bytes[4..<size]
        guard let pathEnd = rest.firstIndex(of: 0),
              let start = rest[pathEnd...].firstIndex(where: { $0 != 0 }) else { return [] }
        return rest[start...].split(separator: 0, maxSplits: count, omittingEmptySubsequences: false)
            .prefix(count)
            .map { String(decoding: $0, as: UTF8.self) }
    }
}
