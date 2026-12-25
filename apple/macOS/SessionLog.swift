import Foundation
import Darwin

/// A flight recorder for session restore. On 2026-11-24 a relaunch brought back tabs a day out of date:
/// session.json no longer matched the conversations running at quit, and the app that wrote it was gone,
/// so nothing said why. Now each launch keeps the file it restored from (session.prev.json), and
/// session.log beside it records what the saves wrote: one line when the saved tabs change, not one per
/// save. It also logs a save that failed, a stretch with no saves, a session.json some other process wrote,
/// and a shell Knife started that no tab owns (a live tab the session file can't see). A "launch" line with
/// no "quit" line before it means the previous run was killed or crashed. Rolled to session.log.1 past 512 KB.
enum SessionLog {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Instance.supportFolder)
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// A date as the log's own timestamps show it (local time).
    static func time(_ date: Date?) -> String { date.map { stamp.string(from: $0) } ?? "?" }

    static func log(_ line: String) {
        let fm = FileManager.default
        let url = folder.appendingPathComponent("session.log")
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 512 * 1024 {
            let old = folder.appendingPathComponent("session.log.1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        let data = Data("\(stamp.string(from: Date())) [\(getpid())] \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: url)
        }
    }

    /// One saved tab as "folder conversation": "infinite-machine-crm 02a8f47d", "industrial-design-app agy -c",
    /// "knife-terminal shell". A tab with no folder is "NO-FOLDER", because a restore skips it.
    static func describe(cwd: String?, cmd: String?) -> String {
        let folder = cwd.map { ($0 as NSString).lastPathComponent } ?? "NO-FOLDER"
        guard let cmd, !cmd.isEmpty else { return folder + " shell" }
        if let r = cmd.range(of: "--resume ") { return folder + " " + cmd[r.upperBound...].prefix(8) }
        return folder + " " + cmd
    }

    /// Shells this process started on a terminal that aren't in `known` (every tab's and mini terminal's
    /// shell). Direct children only: a tab's shell is Knife's child. So are helpers, which these checks
    /// leave out: `sh -c sleep 2; kill …` after a close isn't the user's shell, and the `zsh -lc …` that
    /// Manifest and AgentAuth run has no controlling terminal, where a tab's shell has its pty.
    static func untrackedShells(known: Set<pid_t>) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 4096)
        let bytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(getpid()), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        let shell = (TabModel.userShell() as NSString).lastPathComponent
        return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { pid in
            guard pid > 0, !known.contains(pid) else { return false }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,   // fails for a zombie, already gone
                  info.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0 else { return false }
            var buf = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
            return (String(cString: buf) as NSString).lastPathComponent == shell
        }.sorted()
    }
}
