import Foundation

/// Shell commands a Claude Code session left running in the background (a dev server, a watcher).
/// Claude Code runs every Bash tool call as a wrapper shell —
/// `/bin/zsh -c source ~/.claude/shell-snapshots/snapshot-zsh-….sh … && eval '<command>' < /dev/null && pwd -P >| …`
/// (a subshell it forks keeps that argv, hence "don't look below one") —
/// and one started with run_in_background stays alive after the turn. Found in one pass over the
/// process table: parents and names from proc_pidinfo, argv from sysctl, no subprocess.
/// Everything but `commandsByShell` and the two readers under it is pure.
enum BackgroundScan {
    static let marker = "shell-snapshots/snapshot-"
    static let maxLabel = 80

    /// What a Claude Code Bash wrapper runs, one line of at most 80 characters; nil when `argv` isn't one.
    /// The eval's closing quote is followed by `< /dev/null`, except for a command with a heredoc
    /// (Claude Code 2.1.33x leaves the redirect out), where `&& pwd -P` follows it directly.
    static func label(argv: [String]) -> String? {
        guard argv.contains(where: { $0.contains(marker) }) else { return nil }
        let line = argv.joined(separator: " ")
        var text: String
        if let m = line.firstMatch(of: #/&& eval '(.*)'(?: \\?< \/dev\/null| && pwd -P|\s*$)/#.dotMatchesNewlines()) {
            text = String(m.1)
                .replacingOccurrences(of: #"'"'"'"#, with: "'")    // how the command's own ' are quoted
                .replacingOccurrences(of: #"'\''"#, with: "'")
        } else {   // a wrapper of some other shape: its script, without the snapshot it sources
            text = argv.firstIndex(of: "-c").map { argv[($0 + 1)...].joined(separator: " ") } ?? line
            if text.hasPrefix("source "), let and = text.range(of: " && ") { text = String(text[and.upperBound...]) }
        }
        return clip(text)
    }

    /// Whitespace (newlines included) collapsed to single spaces, cut to `maxLabel` characters.
    static func clip(_ s: String) -> String {
        let one = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.count > maxLabel ? String(one.prefix(maxLabel - 1)) + "…" : one
    }

    /// Under each shell, the labels of the descendants `label` recognises, in pid order. A recognised
    /// process is not looked below: what a background command starts is part of it.
    static func commands(under shells: Set<pid_t>, parents: [pid_t: pid_t],
                         label: (pid_t) -> String?) -> [pid_t: [String]] {
        var children: [pid_t: [pid_t]] = [:]
        for (pid, ppid) in parents where pid != ppid { children[ppid, default: []].append(pid) }
        var out: [pid_t: [String]] = [:]
        for shell in shells {
            var found: [(pid_t, String)] = []
            var seen: Set<pid_t> = [shell]
            var stack = children[shell] ?? []
            while let pid = stack.popLast() {
                guard seen.insert(pid).inserted else { continue }
                if let l = label(pid) { found.append((pid, l)); continue }
                stack += children[pid] ?? []
            }
            if !found.isEmpty { out[shell] = found.sorted { $0.0 < $1.0 }.map(\.1) }
        }
        return out
    }

    /// The argument strings in a KERN_PROCARGS2 buffer: argc, the executable path, NUL padding,
    /// then argc NUL-terminated strings (the environment after them is never read).
    static func parseProcArgs(_ buf: [UInt8]) -> [String]? {
        guard buf.count > 4 else { return nil }
        let argc = buf.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0 else { return nil }
        var i = 4
        while i < buf.count, buf[i] != 0 { i += 1 }   // executable path
        while i < buf.count, buf[i] == 0 { i += 1 }   // padding
        var args: [String] = []
        while args.count < argc, i < buf.count {
            let start = i
            while i < buf.count, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args.count == argc ? args : nil
    }

    /// For each shell, the background commands among its descendants. One pass over the process
    /// table, argv read only for processes named like a shell; about a millisecond. Off the main thread.
    static func commandsByShell(_ shells: Set<pid_t>) -> [pid_t: [String]] {
        guard !shells.isEmpty else { return [:] }
        let table = processTable()
        return commands(under: shells, parents: table.mapValues(\.ppid)) { pid in
            guard table[pid]?.name.hasSuffix("sh") == true, let a = argv(of: pid) else { return nil }
            return label(argv: a)
        }
    }

    /// Every process's parent and short name (the kernel's 16-character p_comm).
    static func processTable() -> [pid_t: (ppid: pid_t, name: String)] {
        var out: [pid_t: (ppid: pid_t, name: String)] = [:]
        let cap = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard cap > 0 else { return out }
        var pids = [pid_t](repeating: 0, count: Int(cap) / MemoryLayout<pid_t>.size + 64)
        let got = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard got > 0 else { return out }
        for pid in pids.prefix(Int(got) / MemoryLayout<pid_t>.size) where pid > 0 {
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            guard proc_pidinfo(pid, Int32(PROC_PIDT_SHORTBSDINFO), 0, &info, size) == size else { continue }
            let name = withUnsafeBytes(of: &info.pbsi_comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            out[pid] = (pid_t(info.pbsi_ppid), name)
        }
        return out
    }

    /// A process's argv, from the kernel (KERN_PROCARGS2). nil when it's gone or not ours to read.
    static func argv(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        return parseProcArgs(Array(buf.prefix(size)))
    }
}
