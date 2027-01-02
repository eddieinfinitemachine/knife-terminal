import Foundation
import KnifeKit

/// The board's recaps: for each session, a model's read of where the work stands and what's
/// waiting on you (RecapWriter). Written by `claude -p` on haiku with this app's account, at most
/// two at a time, and kept in recaps.json so a relaunch or reopening the board doesn't pay for
/// them again. Only the board's refresh asks for them, so nothing runs while the board is closed.
@MainActor
final class RecapStore: ObservableObject {
    static let shared = RecapStore()

    @Published private(set) var recaps: [String: SessionRecap]   // transcript path → recap
    @Published private(set) var pending: Set<String> = []        // queued or being written
    @Published private(set) var failed: [String: Date] = [:]     // keys whose last attempt failed, and when

    private struct Job: Sendable { var messages: [ChatMessage]; var status: String; var lastId: String }
    private var queue: [(key: String, job: Job)] = []
    private var running = 0
    private var seen: [String: String] = [:]   // each key's last message at the previous refresh

    private static let maxRunning = 2          // this Mac has had load trouble: don't raise it
    private static let retryAfter: TimeInterval = 60
    private static let rewriteAfter: TimeInterval = 20
    private static let keepFor: TimeInterval = 7 * 86_400
    private static let file = SessionLog.folder.appendingPathComponent("recaps.json")

    init() {
        let saved = (try? Data(contentsOf: Self.file)).flatMap { try? JSONDecoder().decode([String: SessionRecap].self, from: $0) }
        recaps = (saved ?? [:]).filter { $0.value.at.timeIntervalSinceNow > -Self.keepFor }
    }

    /// The live status as the recap prompt words it.
    static func status(_ s: TabStatus) -> String {
        switch s {
        case .working: "working (the agent is mid-turn)"
        case .idle: "idle (the agent's turn has ended)"
        case .needsInput: "needs input (a permission prompt or question is on screen)"
        case .ready: "ready (the agent finished and the person has not looked yet)"
        }
    }

    /// Called for every card on each board refresh; queues a recap when the card's is stale.
    /// `messages` is the transcript's tail, its last message the one the recap will be current for.
    func want(key: String, messages: [ChatMessage], status: String, working: Bool) {
        guard let lastId = messages.last?.id else { return }
        // Only an end that has held for one refresh (2 s): a turn's last message can land just after its
        // Stop, and sub-agents left running keep appending. And not more than one rewrite in 20 s, so a
        // transcript that never settles can't turn into a call every few seconds.
        let settled = seen[key] == lastId
        seen[key] = lastId
        guard settled, RecapWriter.isStale(recaps[key], lastId: lastId, working: working),
              recaps[key].map({ -$0.at.timeIntervalSinceNow > Self.rewriteAfter }) ?? true else { return }
        let job = Job(messages: messages, status: status, lastId: lastId)
        if let i = queue.firstIndex(where: { $0.key == key }) { queue[i].job = job; return } // still waiting: write the newest
        guard !pending.contains(key), failed[key].map({ -$0.timeIntervalSinceNow > Self.retryAfter }) ?? true else { return }
        enqueue(key, job)
    }

    /// "try again" / "rewrite recap": write this one now, whatever its age, staleness or backoff,
    /// still through the queue (two at a time). A key already queued gets the newest tail instead.
    func rewrite(key: String, messages: [ChatMessage], status: String) {
        guard let lastId = messages.last?.id else { return }
        failed[key] = nil
        let job = Job(messages: messages, status: status, lastId: lastId)
        if let i = queue.firstIndex(where: { $0.key == key }) { queue[i].job = job; return }
        guard !pending.contains(key) else { return }   // being written right now
        enqueue(key, job)
    }

    private func enqueue(_ key: String, _ job: Job) {
        queue.append((key, job))
        pending.insert(key)
        next()
    }

    private func next() {
        while running < Self.maxRunning, !queue.isEmpty {
            let (key, job) = queue.removeFirst()
            running += 1
            let cwd = Manifest.dir + "/recap"
            Task.detached {
                let out = RecapWriter.prompt(messages: job.messages, status: job.status).flatMap { Self.write($0, cwd: cwd) }
                await self.finish(key, lastId: job.lastId, out)
            }
        }
    }

    private func finish(_ key: String, lastId: String, _ out: (recap: String, waiting: String, next: String)?) {
        running -= 1
        pending.remove(key)
        if let out {
            recaps[key] = SessionRecap(recap: out.recap, waiting: out.waiting, next: out.next, lastId: lastId, at: Date())
            if failed[key] != nil { failed[key] = nil }
            save()
            if !out.waiting.isEmpty { SecondLook.found(transcript: key) }
        } else {
            failed[key] = Date()   // no output or no usable JSON: leave the key alone for a minute
        }
        next()
    }

    /// One headless call, nothing of the user's setup loaded (no tools, MCP servers, hooks,
    /// settings or slash commands: it only reads the prompt) and no session file left behind.
    /// Not --bare: that skips the OAuth login. Knife 2 asks with its own account. Blocks for up
    /// to a minute: off the main thread only (the queue's detached task, or `--qa recap`).
    nonisolated static func write(_ prompt: String, cwd: String) -> (recap: String, waiting: String, next: String)? {
        let argv = ["claude", "-p", "--model", "haiku", "--no-session-persistence", "--strict-mcp-config",
                    "--tools", "", "--disable-slash-commands", "--setting-sources", "",
                    "--system-prompt", RecapWriter.system, "--output-format", "text"]
        let env = Instance.claudeConfigDir.map { ["CLAUDE_CONFIG_DIR": $0] } ?? [:]
        return Manifest.run(argv, cwd: cwd, timeout: 60, stdin: Data(prompt.utf8), env: env).flatMap(RecapWriter.parse)
    }

    private func save() {
        try? FileManager.default.createDirectory(at: SessionLog.folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(recaps).write(to: Self.file, options: .atomic)
    }
}
