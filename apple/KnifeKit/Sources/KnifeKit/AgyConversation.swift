import Foundation

// ─── Which agy conversation a tab has open, and what agy calls it ───
// The Antigravity CLI (`agy`, checked against 1.5.23) never sets a terminal title, so an agy tab would only
// ever show its folder. agy keeps its own titles: every running agy holds
// `~/.gemini/antigravity-cli/presence/<conversation id>.lock` open for the conversation it has up (one per
// sub-agent conversation too; none before the first prompt), and `conversation_summaries.db` beside it has a
// row per conversation whose `title` agy fills in after its first reply. The app reads both (AgyTitles.swift,
// libproc + SQLite); the decisions are here, where they can be tested without a process or a database.

public enum AgyConversation {
    /// One `conversation_summaries` row, as much of it as the choice needs.
    public struct Summary: Equatable, Sendable {
        public var id: String
        public var title: String
        public var parent: String       // parent_conversation_id: "" for a conversation of its own
        public var depth: Int           // nesting_depth: 0 for a conversation of its own
        public var modified: String     // last_modified_time, "2026-11-22 21:05:09.559537+00:00": sorts as text
        public var run: Run             // status, not_fully_idle, and how many of its sub-agents are RUNNING
        public init(id: String, title: String, parent: String = "", depth: Int = 0, modified: String = "", run: Run = .gone) {
            self.id = id; self.title = title; self.parent = parent; self.depth = depth; self.modified = modified; self.run = run
        }
        public var isTopLevel: Bool { parent.isEmpty && depth == 0 }
    }

    /// Whether a conversation's turn is over, as agy itself records it. agy sends no sub-agent hooks, so a
    /// swarm still running after the main agent's Stop is only visible here.
    public struct Run: Equatable, Sendable {
        public var running: Bool        // status CASCADE_RUN_STATUS_RUNNING: the main agent is mid-turn
        public var notFullyIdle: Bool   // not_fully_idle: something it started still runs
        public var runningChildren: Int // rows whose parent_conversation_id is it, RUNNING
        public init(running: Bool, notFullyIdle: Bool, runningChildren: Int) {
            self.running = running; self.notFullyIdle = notFullyIdle; self.runningChildren = runningChildren
        }
        public init(status: String, notFullyIdle: Bool, runningChildren: Int) {
            self.init(running: status == "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: notFullyIdle, runningChildren: runningChildren)
        }
        /// No agy left in the tab (killed mid-turn sends no hook): nothing of its runs.
        public static let gone = Run(running: false, notFullyIdle: false, runningChildren: 0)

        /// Sub-agents running after the main agent stopped: at least 1 while agy says it isn't fully idle,
        /// even when no child row says RUNNING. 0 while the main agent itself runs: its turn shows as working.
        public var subAgents: Int {
            guard !running else { return 0 }
            return notFullyIdle ? max(1, runningChildren) : runningChildren
        }
        public var fullyIdle: Bool { !running && subAgents == 0 }
    }

    /// One tab's state as the app tracks it, for `step`.
    public struct TabRun: Equatable, Sendable {
        public var mainDone: Bool       // a Stop came this turn
        public var finishPending: Bool  // that Stop's finish (green, chime) is waiting out its quiet window
        public var held: Bool           // the finish is held until the sub-agents are done
        public var working: Bool        // the tab shows working
        public var idleSeen: Bool       // the last pass found it fully idle while it showed working
        public var quiet: Double        // seconds since its last hook
        public var lastHookAgy: Bool    // that hook was agy's (so working came from agy)
        public init(mainDone: Bool = false, finishPending: Bool = false, held: Bool = false, working: Bool = false,
                    idleSeen: Bool = false, quiet: Double = 0, lastHookAgy: Bool = true) {
            self.mainDone = mainDone; self.finishPending = finishPending; self.held = held; self.working = working
            self.idleSeen = idleSeen; self.quiet = quiet; self.lastHookAgy = lastHookAgy
        }
    }

    /// What one read of agy's run state does to a tab.
    public struct Step: Equatable, Sendable {
        public var subAgents = 0        // the tab's agy sub-agent count from now on
        public var hold = false         // cancel the pending finish and hold it for the sub-agents
        public var finish = false       // the held finish goes now (green, chime, review)
        public var idleSeen = false     // carry to the next pass
        public var clearStale = false   // quietly stop showing working: no chime, no attention, no alert
        public init(subAgents: Int = 0, hold: Bool = false, finish: Bool = false, idleSeen: Bool = false, clearStale: Bool = false) {
            self.subAgents = subAgents; self.hold = hold; self.finish = finish; self.idleSeen = idleSeen; self.clearStale = clearStale
        }
    }

    /// The seconds without a hook before a stale working is cleared: a long model call sends no hooks, but
    /// agy says RUNNING then, so this only guards against reading agy's row mid-write.
    public static let staleQuiet: Double = 30

    /// Sub-agents running → the count, and a pending finish is held (a Stop that said fullyIdle while its
    /// children still ran: the db decides). Fully idle → a held finish goes; a tab still showing working is
    /// cleared quietly once two passes in a row agree and no hook came for `staleQuiet`, but only when its
    /// last hook was agy's (a plain shell that later ran Claude is Claude's hooks' business).
    public static func step(_ run: Run, _ tab: TabRun) -> Step {
        if run.running { return Step() }
        let n = run.subAgents
        if n > 0 { return Step(subAgents: n, hold: tab.mainDone && tab.finishPending && !tab.held) }
        if tab.held { return Step(finish: true) }
        let seen = tab.working && !tab.finishPending
        return Step(idleSeen: seen,
                    clearStale: seen && tab.idleSeen && tab.quiet >= staleQuiet && tab.lastHookAgy)
    }

    /// The conversation a tab has open, and agy's title for it; nil title until agy has written one.
    public struct Pick: Equatable, Sendable {
        public var id: String
        public var title: String?
        public init(id: String, title: String?) { self.id = id; self.title = title }
    }

    /// A conversation id as agy writes it (a UUID): safe to put on a command line.
    public static func isConversationId(_ s: String) -> Bool {
        s.count == 36 && UUID(uuidString: s) != nil
    }

    /// `…/.gemini/antigravity-cli/presence/<uuid>.lock` → the uuid; nil for any other open file.
    public static func id(fromLockPath path: String) -> String? {
        let dir = "/.gemini/antigravity-cli/presence/"
        guard let r = path.range(of: dir, options: .backwards), path.hasSuffix(".lock") else { return nil }
        let name = path[r.upperBound...].dropLast(".lock".count)
        guard !name.contains("/") else { return nil }
        let id = String(name)
        return isConversationId(id) ? id : nil
    }

    /// Of the conversations one agy has open (`ids`, from its presence locks) and the rows found for them,
    /// the one the tab is in. A conversation of its own beats a sub-agent's (newest first among equals);
    /// with only sub-agent rows, the conversation they belong to; with no row for exactly one id, that id
    /// (a conversation agy hasn't written yet). nil when it can't tell: the caller keeps what it knew.
    public static func pick(ids: [String], rows: [Summary]) -> Pick? {
        let mine = rows.filter { ids.contains($0.id) }
        if let top = mine.filter(\.isTopLevel).max(by: { $0.modified < $1.modified }) {
            return Pick(id: top.id, title: top.title.isEmpty ? nil : top.title)
        }
        let missing = ids.filter { id in !mine.contains { $0.id == id } }
        if missing.count == 1, let only = missing.first { return Pick(id: only, title: nil) }
        if let sub = mine.filter({ isConversationId($0.parent) }).max(by: { $0.modified < $1.modified }) {
            return Pick(id: sub.parent, title: nil)
        }
        return nil
    }

    /// What brings this conversation back after a relaunch: `agy --conversation <id>`; nil for no id or a
    /// malformed one (the caller falls back to `agy -c`, the folder's most recent).
    public static func restoreCommand(conversation: String?) -> String? {
        guard let conversation, isConversationId(conversation) else { return nil }
        return "agy --conversation \(conversation)"
    }

    /// The conversation an agy command resumes: "agy --conversation <id>", "agy -r <id>", "agy --resume <id>"
    /// or "--conversation=<id>" → the id. nil for "agy", "agy -c" and anything that isn't agy.
    public static func conversation(inCommand cmd: String?) -> String? {
        let words = cmd?.split(separator: " ").map(String.init) ?? []
        guard words.first == "agy" else { return nil }
        for (i, w) in words.enumerated() {
            if ["--conversation", "--resume", "-r"].contains(w), i + 1 < words.count, isConversationId(words[i + 1]) {
                return words[i + 1]
            }
            for flag in ["--conversation=", "--resume="] where w.hasPrefix(flag) {
                let id = String(w.dropFirst(flag.count))
                if isConversationId(id) { return id }
            }
        }
        return nil
    }
}
