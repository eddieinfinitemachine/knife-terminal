import AppKit
import Darwin
import Foundation
import KnifeKit
import LocalAuthentication

/// What the sidebar and the bottom bar show of Chief. On its own, and set only when it differs: Chief's
/// snapshot changes every 2 s, and the sidebar must not redraw for that.
@MainActor
final class ChiefBadge: ObservableObject {
    @Published private(set) var needsYou = 0
    @Published private(set) var notes: [String: ChiefFolderNote] = [:]

    fileprivate func update(_ snap: ChiefSnapshot, down: Bool) {
        let asks = down ? [] : snap.asks(), now = Date().timeIntervalSince1970 * 1000
        let keys = Set(snap.projects.map(\.projectKey) + asks.compactMap(\.projectKey))
        let notes = down ? [:] : keys.reduce(into: [:]) { $0[$1] = snap.note(for: $1, asks: asks, nowMs: now) }
        if needsYou != asks.count { needsYou = asks.count }
        if self.notes != notes { self.notes = notes }
    }
}

/// Off-main Unix domain socket client for the local Chief daemon (`~/.knife/chief.sock`).
/// Never blocks SwiftUI `body` or main thread; reconnects cleanly when Chief restarts.
@MainActor
final class ChiefClient: ObservableObject {
    static let shared = ChiefClient()

    @Published private(set) var snapshot: ChiefSnapshot = .empty { didSet { badge.update(snapshot, down: link.isDown) } }
    @Published private(set) var link = ChiefLink.connecting { didSet { if link != oldValue { badge.update(snapshot, down: link.isDown) } } }
    /// Why the last thing he asked for didn't happen; stays until he hides it or something works.
    @Published var problem: String?
    @Published private(set) var starting = false
    /// Asks whose button he pressed, until Chief has done it.
    @Published private(set) var busy: Set<String> = []
    let badge = ChiefBadge()

    nonisolated static var socketPath: String {
        NSHomeDirectory() + "/.knife/chief.sock"
    }

    private var pollTimer: Timer?
    private var inFlight = false
    private var misses = 0
    /// Hooks and focus changes, in order. Snapshots and his own actions wait for an answer elsewhere, so a slow
    /// one holds nothing up.
    private let ioQueue = DispatchQueue(label: "com.zelig.knife.chief-io", qos: .utility)
    private let askQueue = DispatchQueue(label: "com.zelig.knife.chief-ask", qos: .userInitiated, attributes: .concurrent)

    private init() {}

    func start() {
        guard pollTimer == nil else { return }
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Coordination guard called by `TabModel.autoAnswer` before auto-picking option 1.
    func shouldSuppressAutoAnswer(tabId: Int) -> Bool {
        ChiefFreeze.shouldSuppressAutoAnswer(
            tabId: tabId,
            connected: link == .running || link == .slow,
            snapshot: snapshot,
            nowMs: Date().timeIntervalSince1970 * 1000
        )
    }

    func refresh() {
        guard !inFlight else { return }
        inFlight = true
        askQueue.async { [weak self] in
            let res = Self.rpcSync(method: "snapshot", params: [:], wait: 5)
            let snap = (try? res.get()).flatMap { Self.decodeResult(ChiefSnapshot.self, from: $0) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inFlight = false
                if let snap {
                    self.misses = 0
                    self.link = .running
                    self.snapshot = snap
                    return
                }
                self.misses += 1
                var miss = ChiefLink.Miss.noAnswer
                if case .failure(let err) = res, let err = err as? SocketError, case .connectFailed = err { miss = .refused }
                self.link = .after(miss, count: self.misses, hadAnswer: self.snapshot.ts > 0)
            }
        }
    }

    // ─── Fire-and-forget event forwarding from Knife hooks & focus changes ───

    nonisolated func notifyHook(tabId: Int, type: String) {
        ioQueue.async {
            _ = Self.rpcSync(method: "hook.event", params: ["tabId": tabId, "type": type], expectReply: false)
        }
    }

    nonisolated func notifyFocus(tabId: Int?, appActive: Bool) {
        ioQueue.async {
            var params: [String: Any] = ["appActive": appActive]
            if let tabId { params["tabId"] = tabId }
            _ = Self.rpcSync(method: "focus.changed", params: params, expectReply: false)
        }
    }

    // ─── What he does on the Chief screen ───

    func setMode(_ mode: ChiefMode) {
        let prev = snapshot.mode
        snapshot.mode = mode
        send("mode.set", ["mode": mode.rawValue]) { [weak self] ok in
            if !ok { self?.snapshot.mode = prev }
        }
    }

    /// Hands Chief one job per line. `done(false)`: it didn't take them, so the text goes back in the field.
    func give(_ jobs: [String], projectKey: String?, agent: String, done: @escaping (Bool) -> Void) {
        var params: [String: Any] = ["preferredRuntime": agent]
        if jobs.count == 1 { params["prompt"] = jobs[0] } else { params["prompts"] = jobs }
        if let projectKey, !projectKey.isEmpty { params["projectKey"] = projectKey }
        let now = Date().timeIntervalSince1970 * 1000
        snapshot.goals.insert(contentsOf: jobs.reversed().map {
            ChiefGoal(id: UUID().uuidString, title: $0, prompt: $0, projectKey: projectKey, preferredRuntime: agent, createdAt: now, updatedAt: now)
        }, at: 0) // shown at once; the next snapshot has the real ones
        send(jobs.count == 1 ? "goal.create" : "goal.batchCreate", params, done: done)
    }

    func settle(_ ask: ChiefAsk, _ resolution: String, answer: String? = nil) {
        var params: [String: Any] = ["decisionId": ask.id, "resolution": resolution]
        if let answer { params["replyText"] = answer }
        send("decision.resolve", params, busy: ask.id) { [weak self] ok in
            if ok, resolution != "open_worktree" { self?.snapshot.decisions.removeAll { $0.id == ask.id } }
        }
    }

    /// Answers an ask in his own words, or with one of a phone job's choices.
    func answer(_ ask: ChiefAsk, _ text: String) {
        guard let conversation = ask.conversationId, snapshot.questions.contains(where: { $0.messageId == ask.id }) else {
            settle(ask, "edit", answer: text)
            return
        }
        send("job.answer", ["conversationId": conversation, "messageId": ask.id, "text": text], busy: ask.id) { [weak self] ok in
            if ok { self?.snapshot.questions.removeAll { $0.messageId == ask.id } }
        }
    }

    /// A yes counts only after Touch ID or his password, and only for the text that was on screen when he gave it.
    func approve(_ ask: ChiefAsk) {
        guard let exact = ask.quote, ask.showsAll, !busy.contains(ask.id) else { return }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            problem = "Approving needs Touch ID or a password on this Mac. Nothing was approved."
            return
        }
        busy.insert(ask.id)
        Task {
            let yes = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "approve this: \(ChiefWords.short(ask.sentence, 80))")) ?? false
            busy.remove(ask.id)
            guard yes else { return }
            guard snapshot.questions.first(where: { $0.messageId == ask.id })?.exact == exact else {
                problem = "That changed or was already settled, so nothing was approved."
                return
            }
            settleApproval(ask, approved: true)
        }
    }

    func decline(_ ask: ChiefAsk) { settleApproval(ask, approved: false) }

    private func settleApproval(_ ask: ChiefAsk, approved: Bool) {
        guard let conversation = ask.conversationId else { return }
        send("job.answer", ["conversationId": conversation, "messageId": ask.id, "approved": approved], busy: ask.id) { [weak self] ok in
            if ok { self?.snapshot.questions.removeAll { $0.messageId == ask.id } }
        }
    }

    /// "Which project is this for?": the job starts over with the project named.
    func choose(_ projectKey: String, for ask: ChiefAsk) {
        guard let goal = snapshot.goals.first(where: { $0.id == ask.goalId }) else { return }
        send("goal.create", ["prompt": goal.prompt, "preferredRuntime": goal.preferredRuntime, "projectKey": projectKey], busy: ask.id) { [weak self] ok in
            if ok { self?.drop(ask) }
        }
    }

    func drop(_ ask: ChiefAsk) {
        if let id = ask.goalId { send("goal.cancel", ["goalId": id]) }
        settle(ask, "dismissed")
    }

    func stop(_ goal: ChiefGoal) {
        if let i = snapshot.goals.firstIndex(where: { $0.id == goal.id }) { snapshot.goals[i].status = "cancelled" }
        if let conversation = goal.conversationId {
            send("job.stop", ["conversationId": conversation])
        } else {
            if let worker = snapshot.threads.first(where: { $0.goalId == goal.id }) { send("thread.interrupt", ["threadId": worker.id]) }
            send("goal.cancel", ["goalId": goal.id])
        }
    }

    enum Combined: String { case openIntegration, createCombinedPr, resetIntegration }

    func combined(_ what: Combined, projectKey: String) {
        send("project." + what.rawValue, ["projectKey": projectKey], busy: projectKey)
    }

    func setAutonomy(_ thread: ChiefThread, _ autonomy: ChiefAutonomy) {
        if let i = snapshot.threads.firstIndex(where: { $0.id == thread.id }) { snapshot.threads[i].autonomy = autonomy }
        send("thread.setAutonomy", ["threadId": thread.id, "autonomy": autonomy.rawValue])
    }

    func focusThread(_ threadId: String) {
        send("thread.focus", ["threadId": threadId])
    }

    /// Starts Chief, or starts it afresh when it has stopped answering.
    func startDaemon() {
        guard !starting else { return }
        starting = true
        problem = nil
        askQueue.async { [weak self] in
            let uid = getuid()
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            proc.arguments = ["kickstart", "-k", "gui/\(uid)/com.zelig.chief"]
            let errPipe = Pipe()
            proc.standardError = errPipe
            proc.standardOutput = Pipe()
            var errText: String?
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus != 0 {
                    let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    errText = msg.isEmpty ? "it isn’t set up on this Mac" : msg
                }
            } catch {
                errText = error.localizedDescription
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.starting = false
                if let errText { self.problem = "Chief couldn’t start: \(errText)" }
                self.refresh()
            }
        }
    }

    /// `busy`: what shows as being worked on until Chief is done with it.
    private func send(_ method: String, _ params: [String: Any], busy id: String? = nil, done: ((Bool) -> Void)? = nil) {
        if let id { busy.insert(id) }
        askQueue.async { [weak self] in
            // Checking a job again or putting it on GitHub takes a while
            let res = Self.rpcSync(method: method, params: params, wait: 120)
            var wrong: String?
            switch res {
            case .success(let data): wrong = (try? JSONDecoder().decode(RpcFailure.self, from: data))?.error.message
            case .failure(SocketError.noReply): break // it has it, and is still at it
            case .failure(let err): wrong = err.localizedDescription
            }
            let problem = wrong.map { "That didn’t work: \($0)" }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let id { self.busy.remove(id) }
                self.problem = problem
                done?(problem == nil)
                self.refresh()
            }
        }
    }

    // ─── Low-level AF_UNIX JSON-RPC round-trip ───

    private struct RpcEnvelope<T: Decodable>: Decodable {
        let result: T?
    }

    private struct RpcFailure: Decodable {
        struct Reason: Decodable { let message: String }
        let error: Reason
    }

    nonisolated private static func decodeResult<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        try? JSONDecoder().decode(RpcEnvelope<T>.self, from: data).result
    }

    private enum SocketError: LocalizedError {
        case connectFailed(Int32)
        case writeFailed
        case noReply

        var errorDescription: String? {
            switch self {
            case .connectFailed: "Chief isn’t running."
            case .writeFailed, .noReply: "Chief didn’t answer."
            }
        }
    }

    nonisolated private static func rpcSync(
        method: String,
        params: [String: Any],
        expectReply: Bool = true,
        wait: Int = 2
    ) -> Result<Data, Error> {
        let path = Self.socketPath
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(SocketError.connectFailed(errno)) }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: wait, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1 // Chief going away mid-write is an error here, not the end of Knife
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(path.utf8CString)
        guard utf8.count <= maxLen else { return .failure(SocketError.connectFailed(ENAMETOOLONG)) }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<utf8.count { dst[i] = utf8[i] }
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        guard rc == 0 else { return .failure(SocketError.connectFailed(errno)) }

        var payload: [String: Any] = ["method": method, "params": params]
        if expectReply { payload["id"] = 1 }
        guard var line = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failure(SocketError.writeFailed)
        }
        line.append(0x0A) // newline

        let wrote = line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(fd, base.advanced(by: total), raw.count - total)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        guard wrote else { return .failure(SocketError.writeFailed) }
        if !expectReply { return .success(Data()) }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
            if out.contains(0x0A) { break }
        }
        guard out.contains(0x0A) else { return .failure(SocketError.noReply) }
        if let nl = out.firstIndex(of: 0x0A) { out = out.prefix(upTo: nl) }
        return .success(out)
    }
}
