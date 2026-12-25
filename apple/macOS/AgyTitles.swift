import Foundation
import Darwin
import SQLite3
import KnifeKit

/// agy tabs named like Claude tabs. agy (the Antigravity CLI) never sets a terminal title, but it titles its own
/// conversations: the running agy holds `~/.gemini/antigravity-cli/presence/<conversation id>.lock` open, and
/// `conversation_summaries.db` beside it has that conversation's `title`. One pass reads both for every agy tab:
/// one walk of the process table, the open files of each agy (libproc), one read-only query. No subprocess, no
/// write, nothing created; off the main thread (AppModel.refreshAgyTitles), and in `--qa agy-titles` for every
/// agy on the machine. What to make of what it finds is AgyConversation (KnifeKit).
enum AgyTitles {
    /// One agy process: its parent (the tab's shell), the conversations it holds, and which one is the tab's.
    struct Found: Sendable {
        let pid: pid_t
        let parent: pid_t
        let ids: [String]
        let pick: AgyConversation.Pick?
    }

    struct Pass: Sendable {
        var found: [Found] = []
        /// Why the summaries couldn't be read; nil when they were, or when no agy held a conversation to look up.
        var dbError: String?
        var dbRead = false
        /// The shells with any agent under them, agy or not: a tab whose shell has none has no agy left.
        var agentShells: Set<pid_t> = []
        /// The rows read, by conversation id: the run state of each picked conversation is here.
        var rows: [String: AgyConversation.Summary] = [:]
    }

    static var dbPath: String { NSHomeDirectory() + "/.gemini/antigravity-cli/conversation_summaries.db" }

    /// The agy that is the agent under each of `shells` (as `TabModel.agentsByShell` sees it).
    static func pass(shells: Set<pid_t>) -> Pass {
        let agents = TabModel.agentProcessesByShell(shells)
        var out = pass(agents.compactMap { shell, a in a.agent == "agy" ? (pid: a.pid, parent: shell) : nil })
        out.agentShells = Set(agents.keys)
        return out
    }

    /// Every agy running on this Mac, whoever started it (`--qa agy-titles`).
    static func passAll() -> Pass {
        pass(TabModel.agentProcesses(parentIn: { _ in true }).filter { $0.agent == "agy" }.map { (pid: $0.pid, parent: $0.parent) })
    }

    private static func pass(_ procs: [(pid: pid_t, parent: pid_t)]) -> Pass {
        var out = Pass()
        guard !procs.isEmpty else { return out }
        let held = procs.map { (proc: $0, ids: presenceIds(pid: $0.pid)) }
        let ids = Array(Set(held.flatMap(\.ids))).sorted()
        var rows: [AgyConversation.Summary] = []
        if !ids.isEmpty {
            out.dbRead = true
            switch summaries(ids: ids) {
            case .success(let r): rows = r
            case .failure(let e): out.dbError = e.message
            }
        }
        out.rows = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        out.found = held.map { Found(pid: $0.proc.pid, parent: $0.proc.parent, ids: $0.ids, pick: AgyConversation.pick(ids: $0.ids, rows: rows)) }
        return out
    }

    /// The conversations this agy holds a presence lock for, from its open files (PROC_PIDLISTFDS +
    /// PROC_PIDFDVNODEPATHINFO: what `lsof -p` shows, without lsof). Empty for a fresh agy, or one that's gone.
    static func presenceIds(pid: pid_t) -> [String] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 32) // room for files opened meanwhile
        let got = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return [] }
        var ids: [String] = []
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw in
                raw.baseAddress.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) } ?? ""
            }
            if let id = AgyConversation.id(fromLockPath: path), !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    struct DBFailure: Error { let message: String }

    /// The rows for these conversations. Read-only (the file is never created or written; agy keeps it in WAL
    /// mode and a read-only connection never checkpoints), with a 200 ms busy timeout while agy is writing.
    static func summaries(ids: [String], path: String = dbPath) -> Result<[AgyConversation.Summary], DBFailure> {
        guard FileManager.default.fileExists(atPath: path) else { return .failure(.init(message: "\(path) doesn't exist")) }
        let first = query(ids: ids, path: path, open: path, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX)
        guard case .failure = first else { return first }
        // A read-only connection can't create the -shm file a WAL database needs, so the read fails ("unable to
        // open database file") in the moments after agy checkpoints and removes its -wal and -shm. With no -wal
        // the main file is the whole database: read it as it stands (immutable: no -wal, no -shm, no locks).
        guard !FileManager.default.fileExists(atPath: path + "-wal") else { return first }
        let uri = URL(fileURLWithPath: path).absoluteString + "?immutable=1"
        let plain = query(ids: ids, path: path, open: uri, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI)
        if case .success = plain { return plain }
        return first
    }

    /// One read of `conversation_summaries` over a connection opened as `open` (a path, or a file: URI).
    private static func query(ids: [String], path: String, open: String, flags: Int32) -> Result<[AgyConversation.Summary], DBFailure> {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        let rc = sqlite3_open_v2(open, &db, flags, nil)
        guard rc == SQLITE_OK, let db else { return .failure(.init(message: "opening \(path): " + errorText(db, rc))) }
        sqlite3_busy_timeout(db, 200)
        // the run state too: agy sends no sub-agent hooks, so a swarm still at work after the Stop shows only here
        let sql = "SELECT conversation_id, title, parent_conversation_id, nesting_depth, last_modified_time, status, not_fully_idle, "
            + "(SELECT COUNT(*) FROM conversation_summaries c WHERE c.parent_conversation_id = s.conversation_id "
            + "AND c.status = 'CASCADE_RUN_STATUS_RUNNING') "
            + "FROM conversation_summaries s WHERE conversation_id IN (" + ids.map { _ in "?" }.joined(separator: ",") + ")"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let prc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prc == SQLITE_OK, let stmt else { return .failure(.init(message: "reading \(path): " + errorText(db, prc))) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self) // SQLITE_TRANSIENT: sqlite copies the text
        for (i, id) in ids.enumerated() { sqlite3_bind_text(stmt, Int32(i + 1), id, -1, transient) }
        func text(_ col: Int32) -> String { sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? "" }
        var rows: [AgyConversation.Summary] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return .failure(.init(message: "reading \(path): " + errorText(db, step))) }
            let run = AgyConversation.Run(status: text(5), notFullyIdle: sqlite3_column_int64(stmt, 6) != 0,
                                          runningChildren: Int(sqlite3_column_int64(stmt, 7)))
            rows.append(.init(id: text(0), title: text(1), parent: text(2), depth: Int(sqlite3_column_int64(stmt, 3)),
                              modified: text(4), run: run))
        }
        return .success(rows)
    }

    private static func errorText(_ db: OpaquePointer?, _ rc: Int32) -> String {
        let msg = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? String(cString: sqlite3_errstr(rc))
        return "\(msg) (\(rc))"
    }

    /// One variable from a process's environment (KERN_PROCARGS2), for `--qa`; nil when it isn't ours to read.
    static func environment(_ key: String, of pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        buf = Array(buf.prefix(size))
        let argc = buf.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var i = 4
        while i < buf.count, buf[i] != 0 { i += 1 }   // executable path
        while i < buf.count, buf[i] == 0 { i += 1 }   // padding
        var n = 0
        let prefix = Array((key + "=").utf8)
        while i < buf.count {
            let start = i
            while i < buf.count, buf[i] != 0 { i += 1 }
            if start == i, n >= argc { break }         // the empty string after the environment
            if n >= argc, buf[start..<i].starts(with: prefix) {
                return String(decoding: buf[(start + prefix.count)..<i], as: UTF8.self)
            }
            n += 1
            i += 1
        }
        return nil
    }
}

extension AgyTitles {
    /// `--qa agy-titles`: the pass the app runs, over every agy on this Mac rather than this app's tabs, timed
    /// (five runs), then one line per agy: pid, the KNIFE_TAB it was started with (or -), conversation, agy's run
    /// state for it (status, not_fully_idle, RUNNING children, what Knife makes of them), title.
    static func qa() -> Int32 {
        var pass = Pass()
        var ms: [Double] = []
        for _ in 0..<5 {
            let t = DispatchTime.now().uptimeNanoseconds
            pass = passAll()
            ms.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        }
        print("qa agy-titles: \(pass.found.count) agy processes; \(dbPath): "
              + (pass.dbError ?? (pass.dbRead ? "read" : "not needed")))
        print("qa agy-titles: pass (process walk + open files + one query), 5 runs: "
              + ms.map { String(format: "%.1f ms", $0) }.joined(separator: ", "))
        func time<T>(_ f: () -> T) -> (T, String) {
            let t = DispatchTime.now().uptimeNanoseconds
            let v = f()
            return (v, String(format: "%.1f ms", Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6))
        }
        let (procs, walk) = time { TabModel.agentProcesses(parentIn: { _ in true }).filter { $0.agent == "agy" } }
        let (ids, files) = time { procs.flatMap { presenceIds(pid: $0.pid) } }
        let (_, query) = time { summaries(ids: Array(Set(ids))) }
        print("qa agy-titles: of which process walk (every process's path, where the app reads only its tabs' "
              + "children) \(walk), open files \(files), query \(query)")
        // the app's own entry point, given these agy's parents as if they were its tabs' shells
        let (tabs, tabPass) = time { AgyTitles.pass(shells: Set(pass.found.map(\.parent))) }
        let same = tabs.found.map { "\($0.parent) \($0.pick?.id ?? "-")" }.sorted() == pass.found.map { "\($0.parent) \($0.pick?.id ?? "-")" }.sorted()
        print("qa agy-titles: the tabs' pass over their \(Set(pass.found.map(\.parent)).count) shells: \(tabPass), "
              + (same ? "same conversations" : "DIFFERENT conversations"))
        print("pid\tKNIFE_TAB\tconversation\tstatus\tnot_fully_idle\trunning children\tsub-agents\ttitle")
        for f in pass.found.sorted(by: { $0.pid < $1.pid }) {
            let title: String
            switch (f.pick, f.ids.isEmpty) {
            case (let p?, _): title = p.title ?? "(no title yet)"
            case (nil, true): title = "(no conversation yet)"
            case (nil, false): title = "(can't tell which)"
            }
            let run = f.pick.flatMap { pass.rows[$0.id]?.run }
            let state = run.map { r in
                "\(r.running ? "RUNNING" : "IDLE")\t\(r.notFullyIdle ? 1 : 0)\t\(r.runningChildren)\t"
                    + (r.subAgents > 0 ? "\(r.subAgents) running" : r.fullyIdle ? "fully idle" : "-")
            } ?? "-\t-\t-\t-"
            print("\(f.pid)\t\(environment("KNIFE_TAB", of: f.pid) ?? "-")\t\(f.pick?.id ?? "-")\t\(state)\t\(title)"
                  + (f.ids.count > 1 ? "\t[holds \(f.ids.joined(separator: ","))]" : ""))
        }
        return pass.dbError == nil ? 0 : 1
    }
}
