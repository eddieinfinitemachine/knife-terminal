#if os(macOS)
import Foundation

// ─── Between the phone and Chief ───
// Each Mac runs one: messages from iCloud → claimed → handed to Chief; Chief's events → messages, thread and alert.
// No CloudKit, socket, git or clock of its own: all of it is passed in, so the whole flow runs in tests and in
// `--qa chief-bridge`.
//
// Built to be stopped anywhere. What it is about to do is written down first (`state`, one file), everything it does
// can be done twice (Chief knows a requestId, a message's id comes from its event, an alert's from the event's time),
// and a thing is ticked off only after the other side has it.

/// Ids of the messages a Mac writes: "<thread>.<machine>.<what>". The machine is in there because each Mac's Chief
/// counts its own events, and because an answer belongs to the Mac that asked.
enum ChiefMessageID {
    static func event(_ e: ChiefEvent, machine: String) -> String {
        "\(e.conversationId).\(machine).\(e.seq)" + (e.payload.messageId.map { "." + $0 } ?? "")
    }
    static func ask(thread: String, machine: String, request: String, round: Int) -> String { "\(thread).\(machine).ask.\(round).\(request)" }

    static func parse(_ id: String?, thread: String) -> (machine: String, isAsk: Bool, chiefId: String?)? {
        guard let id, id.hasPrefix(thread + ".") else { return nil }
        let parts = id.dropFirst(thread.count + 1).split(separator: ".", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }
        return (parts[0], parts[1] == "ask", parts[1] == "ask" ? nil : parts.count > 2 ? parts[2] : nil)
    }
}

/// Where the engine keeps what it must not forget.
public protocol ChiefBridgeStore: Sendable {
    func load() -> Data?
    func save(_ data: Data) throws
}

public struct ChiefBridgeFile: ChiefBridgeStore {
    let url: URL
    public init(url: URL) { self.url = url }
    public func load() -> Data? { try? Data(contentsOf: url) }
    public func save(_ data: Data) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) // it holds what was said
    }
}

public final class ChiefBridgeMemory: ChiefBridgeStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    /// Saves fail from now on: the process "dies" before it could tick anything off.
    var broken = false
    public init() {}
    public func load() -> Data? { lock.lock(); defer { lock.unlock() }; return data }
    public func save(_ d: Data) throws {
        lock.lock(); defer { lock.unlock() }
        if broken { throw CocoaError(.fileWriteUnknown) }
        data = d
    }
}

public enum ChiefBridgeStatus: Equatable, Sendable {
    case off, starting, ready, working(Int), notSignedIn, chiefNotRunning, chiefTooOld, trouble(String)

    public var line: String {
        switch self {
        case .off: return "Off"
        case .starting: return "Starting…"
        case .ready: return "Ready"
        case .working(let n): return n == 1 ? "Working on 1 request" : "Working on \(n) requests"
        case .notSignedIn: return "Not signed in to iCloud"
        case .chiefNotRunning: return "Chief isn’t running"
        case .chiefTooOld: return "Chief needs an update"
        case .trouble(let s): return s
        }
    }
}

public actor ChiefBridgeEngine {
    public struct Me: Sendable {
        public var machine: String
        public var displayName: String
        public var role: TalkMachineRole
        public init(machine: String, displayName: String, role: TalkMachineRole) {
            // part of record names and message ids: ASCII, and no "." (ChiefMessageID splits on it)
            self.machine = String(machine.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }.prefix(60))
            self.displayName = displayName; self.role = role
        }
    }

    /// A claim Chief hasn't taken up by then is given back.
    static let acceptWithin: TimeInterval = 20
    /// Unless Chief may have it: it was told and didn't reply. Giving that back could have both Macs doing it.
    static let acceptUnsure: TimeInterval = 120
    /// How old iCloud's view may be when something is decided from it.
    static let fetchEvery: TimeInterval = 10
    /// An unanswered question or approval keeps the Mac awake this long, so the answer finds the job alive.
    static let answerWait: TimeInterval = 1800

    private let me: Me
    private let cloud: any ChiefCloudStore
    private let chief: ChiefJobs
    private let git: any ChiefGitWork
    private let store: any ChiefBridgeStore
    private let projects: @Sendable () async -> [ChiefLocalProject]
    private let awake: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    // ─── What it remembers ───

    struct Waiting: Codable, Equatable {
        var message: TalkMessage
        var seen: Date                    // when this Mac first saw it
        var claimedAt: Date?              // set before claiming: the claim may or may not have landed
        var asked: Bool?                  // held while Eddie answers the freshness question
        var tried: Bool?                  // Chief has been told, and may or may not have heard
        var notBefore: Date?              // Chief refused it, or nobody answered: leave it for a while
    }
    struct Ask: Codable, Equatable {
        var request: String
        var id: String
        var round: Int
        var name: String
        var local: String?                // this Mac's checkout
        var remote: String?
        var branch: String?
        var previousMachine: String?
    }
    struct Heard: Codable, Equatable { var id: String; var at: Date; var line: ChiefJobs.Line }
    struct State: Codable, Equatable {
        var seq = 0
        var inbox: [String: Waiting] = [:]
        var threads: [String: TalkThread] = [:]
        var machines: [String: TalkMachine] = [:]
        var asks: [String: Ask] = [:]            // by thread
        var approvals: [String: String] = [:]    // message id → the exact text it was posted with
        var heard: [String: [Heard]] = [:]       // the last few messages of each thread
        var handled: [String] = []
        var deleted: [String] = []
        var orphans: [String] = []               // deleted on the phone, not yet stopped here
        var published: TalkMachine?
    }
    private var state: State
    private var savedState: State?

    private var status = ChiefBridgeStatus.starting
    private var ticking = false, again = false
    private var prepared = false, preparedAt = Date.distantPast
    private var lastFetch = Date.distantPast
    private var stuck = (seq: 0, times: 0)
    private var handing: String?          // the message being handed to Chief right now
    private var refusal: String?

    public init(me: Me, cloud: any ChiefCloudStore, chief: any ChiefRPC, git: any ChiefGitWork, store: any ChiefBridgeStore,
                projects: @escaping @Sendable () async -> [ChiefLocalProject], awake: @escaping @Sendable () -> Bool,
                now: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.me = me; self.cloud = cloud; self.chief = ChiefJobs(rpc: chief); self.git = git; self.store = store
        self.projects = projects; self.awake = awake; self.now = now; self.log = log
        let old = store.load().flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        state = old ?? State(); savedState = old
    }

    /// False when nothing (readable) was stored: the caller then also has to forget the change token.
    public static func hasState(in store: any ChiefBridgeStore) -> Bool {
        store.load().flatMap { try? JSONDecoder().decode(State.self, from: $0) } != nil
    }

    // ─── One pass ───

    /// `fetch`: something changed in iCloud, don't wait for the next look. Returns the status afterwards.
    @discardableResult
    public func tick(fetch: Bool = false) async -> ChiefBridgeStatus {
        guard me.role != .off else { status = .off; return status }
        if fetch { lastFetch = .distantPast }
        if ticking { again = true; return status } // a push during a pass: go round once more
        ticking = true
        defer { ticking = false }
        repeat {
            again = false
            do { status = try await pass() }
            catch let e as ChiefCloudError { status = e == .notSignedIn ? .notSignedIn : .trouble(e.localizedDescription) }
            catch let e as ChiefRPCError { status = Self.status(of: e) }
            catch { status = .trouble("Can’t save: " + error.localizedDescription) }
        } while again
        return status
    }

    /// Work Chief is doing for the phone, or a question it is waiting on: the Mac shouldn't idle to sleep.
    public var keepsAwake: Bool {
        state.inbox.values.contains { $0.claimedAt != nil && $0.asked != true } || state.threads.values.contains {
            $0.machine == me.machine && ($0.state == .working
                || $0.state == .needsYou && state.asks[$0.id] == nil && now().timeIntervalSince($0.updatedAt) < Self.answerWait)
        }
    }

    /// The Mac is going to sleep: a request Chief doesn't have yet would sleep with it.
    public func willSleep() async {
        guard me.role != .off else { return }
        await giveBackLate(all: true)
        try? persist()
    }

    private func pass() async throws -> ChiefBridgeStatus {
        let t = now()
        if t.timeIntervalSince(lastFetch) >= Self.fetchEvery || t < lastFetch {
            guard await cloud.accountAvailable() else { return .notSignedIn }
            if !prepared, t.timeIntervalSince(preparedAt) >= 60 {
                preparedAt = t
                // without the subscription it still works, by looking every few seconds
                do { try await cloud.prepare(); prepared = true } catch { log("prepare: \(error.localizedDescription)") }
            }
            try await fetch()
            lastFetch = t
        }

        // Asking for events is also how to find out whether Chief is there and knows jobs at all.
        do {
            try await carryEvents()
            while let id = state.orphans.first {
                _ = try await did { try await self.chief.stop(id) }
                state.orphans.removeFirst()
            }
        }
        catch let e as ChiefRPCError {
            // Claim nothing: the other Mac may. And give back what Chief never got.
            await giveBackLate(all: false)
            try persist()
            return Self.status(of: e)
        }
        guard awake() else {
            await giveBackLate(all: true)
            try persist()
            return .ready
        }
        try await handleInbox()
        try await renewLeases()
        try await publish(projects: nil)
        try persist()
        let working = state.threads.values.filter { $0.machine == me.machine && $0.state == .working }.count
        if let refusal { return .trouble("Chief: " + refusal) }
        return working > 0 ? .working(working) : .ready
    }

    private static func status(of e: ChiefRPCError) -> ChiefBridgeStatus {
        switch e {
        case .notRunning: return .chiefNotRunning
        case .noReply: return .trouble("Chief isn’t answering")
        case .tooOld: return .chiefTooOld
        case .refused(let s): return .trouble("Chief: " + s)
        }
    }

    private func persist() throws {
        guard state != savedState else { return }
        if state.handled.count > 3000 { state.handled.removeFirst(1000) }
        if state.deleted.count > 1000 { state.deleted.removeFirst(300) }
        try store.save(JSONEncoder().encode(state))
        savedState = state
    }

    // ─── From iCloud ───

    private func fetch() async throws {
        while true {
            let c = try await cloud.changes()
            absorb(c)
            try persist()          // stored first,
            await cloud.commit(c)  // then ticked off
            if !c.more { return }
        }
    }

    private func absorb(_ c: ChiefChanges) {
        if c.full {
            state.threads = [:]; state.machines = [:]; state.heard = [:]
            state.inbox = state.inbox.filter { $0.value.claimedAt != nil }
        }
        for t in c.threads { state.threads[t.id] = t }
        for m in c.machines { state.machines[m.id] = m }
        for m in c.messages {
            if [.request, .answer, .question, .result].contains(m.kind), !m.text.isEmpty {
                var all = (state.heard[m.threadId] ?? []).filter { $0.id != m.id }
                all.append(Heard(id: m.id, at: m.createdAt, line: .init(role: m.role.rawValue, text: String(m.text.prefix(1500)))))
                state.heard[m.threadId] = Array(all.sorted { $0.at < $1.at }.suffix(12))
            }
            guard m.role == .you, [.request, .answer, .command].contains(m.kind), !m.threadId.isEmpty,
                  !state.handled.contains(m.id), !state.deleted.contains(m.threadId) else { continue }
            if var w = state.inbox[m.id] {
                w.message = m
                if m.claimedBy != nil, m.claimedBy != me.machine { state.inbox[m.id] = nil } else { state.inbox[m.id] = w }
            } else if m.claimedBy == nil {
                state.inbox[m.id] = Waiting(message: m, seen: now())
            } else if m.claimedBy == me.machine, m.kind == .request || now().timeIntervalSince(m.claimedAt ?? .distantPast) < 600 {
                // Ours, but not on our list: the list was lost. Chief knows a request it already has; an old "stop" or
                // answer would hit whatever the thread is doing today.
                state.inbox[m.id] = Waiting(message: m, seen: now(), claimedAt: m.claimedAt ?? now())
            }
        }
        for id in c.deletedThreadIds { forget(id) }
    }

    private func forget(_ thread: String) {
        if let t = state.threads[thread], t.machine == me.machine, [.working, .needsYou].contains(t.state) {
            state.orphans.append(thread) // still running, and nobody could see it any more, or stop it
        }
        state.threads[thread] = nil; state.asks[thread] = nil; state.heard[thread] = nil
        state.inbox = state.inbox.filter { $0.value.message.threadId != thread }
        state.approvals = state.approvals.filter { !$0.key.hasPrefix(thread + ".") }
        state.deleted.append(thread)
    }

    // ─── From Chief ───

    private func carryEvents() async throws {
        while true {
            let page = try await chief.events(after: state.seq)
            if page.events.isEmpty, let last = page.last, last > 0, last < state.seq {
                log("Chief counts from the start again (\(last) after \(state.seq))")
                state.seq = 0
                continue
            }
            let events = page.events.filter { $0.seq > state.seq }.sorted { $0.seq < $1.seq }
            for e in events {
                do { try await carry(e) }
                catch let error as ChiefCloudError where !error.isTransient {
                    // iCloud will never take this one. Say so instead of holding up everything after it.
                    stuck = stuck.seq == e.seq ? (e.seq, stuck.times + 1) : (e.seq, 1)
                    guard error == .tooLarge || stuck.times >= 10 else { throw error }
                    log("event \(e.seq) can't be saved: \(error.localizedDescription)")
                    try await lost(e)
                }
                state.seq = e.seq
                try persist() // only now: iCloud has it
            }
            if events.count < 100 { return }
        }
    }

    private func carry(_ e: ChiefEvent) async throws {
        guard !e.conversationId.isEmpty, !state.deleted.contains(e.conversationId) else { return }
        let p = e.payload, id = ChiefMessageID.event(e, machine: me.machine)
        var kind = TalkMessageKind.notice, text = p.text ?? "", next: TalkThreadState?, alert: (TalkAlertKind, String)?
        var detail = TalkPayload()
        switch e.type {
        case "started":
            kind = .started; next = .working
            text = p.projectName.map { "Working on \($0)" } ?? "Working on it"
        case "progress":
            kind = .progress; next = .working
        case "question":
            kind = .question; next = .needsYou; detail.choices = p.choices
            alert = (.needsYou, text)
        case "approval":
            kind = .approval; next = .needsYou
            detail.approvalTitle = p.title; detail.exact = p.exact; detail.actionKind = p.actionKind
            text = p.title ?? "Needs your approval"
            alert = (.needsYou, Self.approvalAlert(p.actionKind)) // the lock screen gets no part of what is being approved
            state.approvals[id] = p.exact ?? ""
        case "result":
            let ok = p.ok ?? true
            kind = .result; next = ok ? .done : .failed; detail.links = p.links; detail.ok = ok
            alert = (ok ? .done : .failed, text.isEmpty ? (ok ? "Done" : "This didn’t work") : text)
        case "stopped":
            next = .stopped
            if text.isEmpty { text = "Stopped" }
        default:
            if text.isEmpty { return } // a newer Chief's, with nothing to show
        }

        let images = (p.images ?? []).filter { FileManager.default.fileExists(atPath: $0) }.prefix(6).map { URL(fileURLWithPath: $0) }
        try await cloud.save(message: TalkMessage(id: id, threadId: e.conversationId, role: .chief, kind: kind, text: text, payload: detail,
                                                  createdAt: e.at, imageFile: images.first))
        for (i, image) in images.enumerated().dropFirst() { // a message holds one
            try await cloud.save(message: TalkMessage(id: "\(id).image\(i)", threadId: e.conversationId, role: .chief, kind: .notice, text: "",
                                                      createdAt: e.at.addingTimeInterval(Double(i) / 1000), imageFile: image))
        }

        var t = state.threads[e.conversationId] ?? TalkThread(id: e.conversationId, title: "", createdAt: e.at, updatedAt: e.at)
        // Another Mac has gone on with it since: what this one says is shown, but the thread is that Mac's.
        let ours = t.machine == nil || t.machine == me.machine
        if e.type == "started" {
            if let title = p.title, !title.isEmpty { t.title = title }
            if ours { t.projectName = p.projectName ?? t.projectName; t.projectPath = p.projectPath ?? t.projectPath
                      t.runtime = p.runtime ?? t.runtime; t.kind = p.kind ?? t.kind }
        }
        if ours, let next {
            t.state = next; t.machine = me.machine
            t.leaseUntil = next == .working ? now().addingTimeInterval(ChiefTalk.leaseLength) : nil
        }
        if t.title.isEmpty { t.title = String(text.prefix(60)) }
        if !text.isEmpty { t.lastLine = text }
        t.updatedAt = e.at
        if ours { try await put(t) }
        if let alert { try await cloud.postAlert(thread: t, kind: alert.0, text: alert.1) }
    }

    private func lost(_ e: ChiefEvent) async throws {
        let text = "There’s something here that couldn’t be sent to your phone. Look at Chief on the \(me.displayName)."
        try await say(text, id: ChiefMessageID.event(e, machine: me.machine) + ".lost", in: e.conversationId, at: e.at)
        guard ["question", "approval", "result"].contains(e.type), var t = state.threads[e.conversationId], t.machine == me.machine else { return }
        t.state = e.type == "result" ? (e.payload.ok ?? true ? .done : .failed) : .needsYou
        t.leaseUntil = nil; t.lastLine = text; t.updatedAt = e.at
        try await put(t)
        try await cloud.postAlert(thread: t, kind: .needsYou, text: text)
    }

    static func approvalAlert(_ kind: String?) -> String {
        switch kind {
        case "send": return "Needs your OK to send something"
        case "deploy": return "Needs your OK to deploy"
        case "spend": return "Needs your OK to spend money"
        case "merge": return "Needs your OK to merge"
        case "delete": return "Needs your OK to delete something"
        case "schema": return "Needs your OK to change a database"
        default: return "Needs your OK"
        }
    }

    // ─── To Chief ───

    private func handleInbox() async throws {
        var held = Set<String>() // a thread's messages go in order: one that has to wait holds the ones after it
        for w in state.inbox.values.sorted(by: { ($0.message.createdAt, $0.message.id) < ($1.message.createdAt, $1.message.id) }) {
            let m = w.message
            guard !held.contains(m.threadId), let w = state.inbox[m.id], w.asked != true else { continue }
            if let t = w.notBefore, t > now() { held.insert(m.threadId); continue }
            if w.claimedAt == nil {
                guard mayTake(w) else { continue }
                state.inbox[m.id]?.claimedAt = now()
                try persist() // before the claim, so a crash right after it is picked up here
            }
            handing = m.id // from here willSleep leaves it alone: released now, Chief could still get it
            defer { handing = nil }
            guard try await cloud.claim(message: m, machine: me.machine) else {
                state.inbox[m.id] = nil // another Mac has it
                held.insert(m.threadId)
                continue
            }
            do {
                switch m.kind {
                case .request: try await request(m)
                case .answer: try await answer(m)
                default: try await command(m)
                }
                if state.inbox[m.id] == nil { refusal = nil }
            } catch let e as ChiefRPCError {
                held.insert(m.threadId)
                log("Chief didn't take \(m.kind.rawValue) \(m.id): \(e.localizedDescription)")
                handing = nil
                if case .refused(let why) = e { refusal = why; try await letGo(m.id, for: 300) } else { await giveBackLate(all: false) }
            }
        }
    }

    private func mayTake(_ w: Waiting) -> Bool {
        let m = w.message, t = state.threads[m.threadId]
        // Answers go to the Mac that asked, whoever has the thread by now.
        if m.kind == .answer, let asked = ChiefMessageID.parse(m.replyTo, thread: m.threadId) { return m.claimedBy == nil && asked.machine == me.machine }
        guard TalkClaim.mayClaim(m, thread: t, me: me.machine, role: me.role, now: now()) else { return false }
        // A request sent from a phone that was offline is old when it arrives: the main Mac still goes first.
        return me.role == .primary || t?.machine == me.machine || now().timeIntervalSince(w.seen) >= ChiefTalk.backupDelay / 2
    }

    private func finish(_ id: String) throws {
        state.inbox[id] = nil
        if !state.handled.contains(id) { state.handled.append(id) }
        try persist()
    }

    /// Gives a claim back, and doesn't take it again for `pause` seconds.
    private func letGo(_ id: String, for pause: TimeInterval) async throws {
        guard var m = state.inbox[id]?.message else { return }
        m.claimedBy = me.machine
        try await cloud.releaseClaim(message: m)
        m.claimedBy = nil; m.claimedAt = nil
        state.inbox[id]?.message = m
        state.inbox[id]?.claimedAt = nil; state.inbox[id]?.tried = nil
        state.inbox[id]?.notBefore = pause > 0 ? now().addingTimeInterval(pause) : nil
    }

    private func giveBackLate(all: Bool) async {
        for w in state.inbox.values {
            guard let at = w.claimedAt, w.asked != true, w.message.id != handing else { continue }
            let age = now().timeIntervalSince(at)
            guard w.tried == true ? age >= Self.acceptUnsure : all || age >= Self.acceptWithin else { continue }
            do { try await letGo(w.message.id, for: 0) } catch { log("couldn't give back \(w.message.id): \(error.localizedDescription)") }
        }
    }

    // ─── A request ───

    private enum Target { case none, path(String), ask(Ask, String) }

    private func request(_ m: TalkMessage) async throws {
        if let stop = laterStop(than: m) { return try await cancel(m, by: stop) }
        let t = thread(of: m)
        var path = m.payload.projectPath
        if me.role == .backup {
            switch try await target(m, t) {
            case .none: path = nil
            case .path(let p): path = p
            case .ask(let ask, let text): return try await put(ask, text, for: m)
            }
        }
        try await submit(m, path: path)
    }

    private func submit(_ m: TalkMessage, path: String?) async throws {
        var t = thread(of: m)
        let mine = t.machine == me.machine
        var text = m.text
        if let image = m.imageFile { text += "\n\n[A photo from the phone: \(image.path)]" }
        // Chief knows its own conversations; one that began on the other Mac needs telling
        let before = mine ? [] : (state.heard[m.threadId] ?? []).filter { $0.id != m.id && $0.at <= m.createdAt }.map(\.line)
        let duplicate: Bool
        do {
            duplicate = try await chief.submit(.init(requestId: m.id, conversationId: m.threadId, text: text, runtime: m.payload.runtime,
                                                     projectPath: path, context: before.isEmpty ? nil : before))
        } catch ChiefRPCError.noReply { state.inbox[m.id]?.tried = true; throw ChiefRPCError.noReply }
        // Sent a second time after a crash, it may be finished by now: then the events have the last word.
        if !duplicate || !mine || [.sent, .waiting].contains(t.state) {
            t.state = .working
            t.leaseUntil = now().addingTimeInterval(ChiefTalk.leaseLength)
            t.lastLine = m.text
            t.updatedAt = now()
        }
        t.machine = me.machine
        try await put(t)
        log("handed to Chief: \(m.id)")
        try finish(m.id)
    }

    private func thread(of m: TalkMessage) -> TalkThread {
        state.threads[m.threadId] ?? TalkThread(id: m.threadId, title: String(m.text.prefix(60)), lastLine: m.text, createdAt: m.createdAt, updatedAt: m.createdAt)
    }

    /// "Stop" said before the work began.
    private func laterStop(than m: TalkMessage) -> TalkMessage? {
        state.inbox.values.map(\.message).first {
            $0.threadId == m.threadId && $0.kind == .command && $0.payload.command == "stop" && $0.createdAt >= m.createdAt
        }
    }
    private func cancel(_ m: TalkMessage, by stop: TalkMessage) async throws {
        guard try await cloud.claim(message: stop, machine: me.machine) else { return }
        try await stopped(m.threadId, id: stop.id)
        try finish(m.id)
        try finish(stop.id)
    }
    private func stopped(_ thread: String, id: String) async throws {
        try await say("Stopped before it started.", id: "\(thread).\(me.machine).stop.\(id)", in: thread, at: now())
        if var t = state.threads[thread] {
            t.state = .stopped; t.leaseUntil = nil; t.updatedAt = now(); t.lastLine = "Stopped"
            try await put(t)
        }
    }

    // ─── The backup's question: does this Mac have what it needs? ───

    private var primary: TalkMachine? {
        state.machines.values.filter { $0.role == .primary && $0.id != me.machine }.max { $0.lastSeen < $1.lastSeen }
    }

    private func target(_ m: TalkMessage, _ t: TalkThread) async throws -> Target {
        let mine = t.machine == me.machine
        if mine, t.runtime != nil || t.kind != nil, m.payload.projectPath == nil { return .none } // work it already has going
        let there = primary?.projects ?? [], here = await projects()
        var name: String, view: TalkProject?, local: ChiefLocalProject?
        if let p = m.payload.projectPath ?? (mine ? nil : t.projectPath) { // a path on the Mac that reported it
            view = there.first { $0.path == p }
            local = view == nil ? here.first { $0.path == p } : nil
            name = view?.name ?? local?.name ?? t.projectName ?? (p as NSString).lastPathComponent
        } else {
            let guess = try await chief.preview(m.text)
            guard guess.projectPath ?? guess.projectName != nil, guess.projectPath != NSHomeDirectory() else { return .none }
            local = guess.projectPath.flatMap { p in here.first { $0.path == p } }
            if local == nil, let p = guess.projectPath { local = ChiefLocalProject(name: guess.projectName ?? (p as NSString).lastPathComponent, path: p, remote: nil) }
            name = local?.name ?? guess.projectName ?? ""
        }
        // the same project on the other Mac: by its remote, or by name when one of them has none
        func same(_ a: String?, _ b: String?, _ x: String, _ y: String) -> Bool {
            if let a, let b { return ChiefGit.key(a) == ChiefGit.key(b) }
            return x == y
        }
        if view == nil { view = there.first { same($0.remote, local?.remote, $0.name, name) } }
        if local == nil, let v = view { local = here.first { same($0.remote, v.remote, $0.name, v.name) } }
        if local == nil { local = here.first { $0.name == name && view?.remote == nil } }

        let remote = view?.remote ?? local?.remote
        func ask(_ text: String, github: Bool) -> Target {
            .ask(Ask(request: m.id, id: "", round: 1, name: name, local: local?.path, remote: github ? remote : nil, branch: view?.branch,
                     previousMachine: mine ? nil : t.machine), text)
        }
        let begun = !mine && t.machine != nil && [.working, .needsYou].contains(t.state)
        switch TalkClaim.backupPlan(projectInvolved: true, primaryView: view, localRemote: local?.remote) {
        case .run where begun:
            return ask("Your MacBook is in the middle of this on \(name).", github: remote != nil)
        case .run:
            switch await git.refresh(local, to: view!) {
            case .ready(let path): return .path(path)
            case .ownChanges: return ask("The copy of \(name) on the \(me.displayName) has changes of its own, so I haven’t started.", github: true)
            case .unavailable: return ask("I couldn’t get the latest \(name) from GitHub.", github: true)
            }
        case .ask(let can):
            return ask(view == nil ? "I can’t tell whether your MacBook has newer work on \(name)."
                                   : "Your MacBook has newer work on \(name) that isn’t on GitHub.", github: can)
        }
    }

    /// Asks, and holds the request until the answer. Every id and date comes from what is stored: asking again is the same question.
    private func put(_ ask: Ask, _ text: String, for m: TalkMessage) async throws {
        var ask = ask
        ask.id = ChiefMessageID.ask(thread: m.threadId, machine: me.machine, request: m.id, round: ask.round)
        let at = ask.round == 1 ? state.inbox[m.id]?.claimedAt ?? now() : now()
        var p = TalkPayload()
        p.choices = [ChiefTalk.waitForPrimary] + (ask.remote != nil ? [ChiefTalk.useGitHubVersion] : [])
        try await cloud.save(message: TalkMessage(id: ask.id, threadId: m.threadId, role: .chief, kind: .question, text: text, payload: p, createdAt: at))
        var t = thread(of: m)
        t.state = .needsYou; t.machine = me.machine; t.leaseUntil = nil; t.lastLine = text; t.updatedAt = at
        if t.projectName == nil { t.projectName = ask.name }
        try await put(t)
        try await cloud.postAlert(thread: t, kind: .needsYou, text: text)
        state.asks[m.threadId] = ask
        state.inbox[m.id]?.asked = true
        try persist()
    }

    private func answerAsk(_ ask: Ask, _ m: TalkMessage) async throws {
        guard let request = state.inbox[ask.request]?.message else { state.asks[m.threadId] = nil; return try finish(m.id) }
        let said = (m.payload.choice ?? m.text).lowercased()
        if said.contains("github"), let remote = ask.remote {
            let local = await projects().first { $0.path == ask.local } ?? ask.local.map { ChiefLocalProject(name: ask.name, path: $0, remote: remote) }
            if let path = await git.fromGitHub(local, name: ask.name, remote: remote, branch: ask.branch) {
                try await submit(request, path: path) // Chief has it before the question is dropped
                state.asks[m.threadId] = nil
            } else { try await askAgain(ask, request, "I couldn’t get \(ask.name) from GitHub just now.") }
        } else if said.contains("wait") || said.contains("macbook") {
            try await say("OK. This starts when your MacBook wakes up.", id: ask.id + ".wait", in: m.threadId, at: now())
            var t = thread(of: request)
            t.state = .waiting; t.machine = ask.previousMachine; t.leaseUntil = nil; t.updatedAt = now()
            try await put(t)                          // "waiting" first: the MacBook may take the request only then
            try await letGo(ask.request, for: 0)
            state.inbox[ask.request]?.asked = nil
            state.asks[m.threadId] = nil
        } else {
            try await askAgain(ask, request, ask.remote == nil ? "I can only do this once your MacBook is awake." : "Should I wait for your MacBook, or use the version on GitHub?")
        }
        try finish(m.id)
    }
    private func askAgain(_ ask: Ask, _ request: TalkMessage, _ text: String) async throws {
        var next = ask
        next.round += 1 // a new question: the phone answers each one once
        try await put(next, text, for: request)
    }

    // ─── Answers and commands ───

    private func answer(_ m: TalkMessage) async throws {
        let asked = ChiefMessageID.parse(m.replyTo, thread: m.threadId)
        if asked?.isAsk == true {
            if let ask = state.asks[m.threadId], ask.id == m.replyTo { return try await answerAsk(ask, m) }
            return try finish(m.id) // an earlier round's
        }
        var approved = m.payload.approved
        if approved == true, let id = m.replyTo {
            // It covers these exact words and nothing else. If they aren't the ones Chief is waiting to act on, that's a no.
            if let exact = state.approvals[id], !exact.isEmpty, exact == m.payload.exact {} else {
                approved = false
                try await say("Your approval didn’t match what was going to happen, so I didn’t do it.", id: id + ".mismatch", in: m.threadId, at: now())
            }
        }
        let again = state.inbox[m.id]?.tried == true
        state.inbox[m.id]?.tried = true
        try persist()
        let reply = ChiefJobs.Answer(conversationId: m.threadId, messageId: asked?.chiefId ?? m.replyTo ?? "", choice: m.payload.choice,
                                     text: m.text.isEmpty ? nil : m.text, approved: approved)
        let ok = try await did { try await self.chief.answer(reply) }
        if ok {
            if var t = state.threads[m.threadId], t.machine == me.machine, t.state == .needsYou {
                t.state = .working; t.leaseUntil = now().addingTimeInterval(ChiefTalk.leaseLength); t.updatedAt = now()
                try await put(t)
            }
        } else if !again { // said twice after a crash, the second is expected to be too late
            try await say("That question isn’t open any more.", id: m.id + ".late", in: m.threadId, at: now())
        }
        if let id = m.replyTo { state.approvals[id] = nil }
        try finish(m.id)
    }

    /// A refusal is a no: asking again won't change it.
    private func did(_ body: () async throws -> Bool) async throws -> Bool {
        do { return try await body() } catch ChiefRPCError.refused(let why) { log("Chief refused: \(why)"); return false }
    }

    private func command(_ m: TalkMessage) async throws {
        switch m.payload.command {
        case "stop":
            if let ask = state.asks[m.threadId] { // nothing runs yet
                try await stopped(m.threadId, id: m.id)
                state.asks[m.threadId] = nil
                try finish(ask.request)
            } else if try await !did({ try await self.chief.stop(m.threadId) }), var t = state.threads[m.threadId] { // Chief has nothing to stop
                t.state = .stopped; t.leaseUntil = nil; t.updatedAt = now()
                try await put(t)
            }
        case "retarget":
            var path = m.payload.projectPath
            if me.role == .backup, path != nil {
                switch try await target(m, thread(of: m)) {
                case .none: path = nil
                case .path(let p): path = p
                case .ask(let ask, _):
                    try await say("I can’t move this to \(ask.name) here: your MacBook may have newer work on it.", id: "\(m.threadId).\(me.machine).stay.\(m.id)", in: m.threadId, at: now())
                    return try finish(m.id)
                }
            }
            let to = path
            if try await !did({ try await self.chief.retarget(m.threadId, projectPath: to, runtime: m.payload.runtime) }) {
                try await say("That couldn’t be switched.", id: "\(m.threadId).\(me.machine).stay.\(m.id)", in: m.threadId, at: now())
            }
        default: break // a newer phone's
        }
        try finish(m.id)
    }

    // ─── Writing ───

    private func put(_ t: TalkThread) async throws {
        try await cloud.save(thread: t)
        state.threads[t.id] = t
    }
    private func say(_ text: String, id: String, in thread: String, at: Date) async throws {
        try await cloud.save(message: TalkMessage(id: id, threadId: thread, role: .chief, kind: .notice, text: text, createdAt: at))
    }

    private func renewLeases() async throws {
        for var t in state.threads.values where t.machine == me.machine && t.state == .working {
            guard (t.leaseUntil ?? .distantPast).timeIntervalSince(now()) <= ChiefTalk.leaseLength - ChiefTalk.leaseRenewal else { continue }
            t.leaseUntil = now().addingTimeInterval(ChiefTalk.leaseLength)
            try await put(t)
        }
    }

    // ─── This Mac's own record ───

    /// `projects` nil: only who this is. Saved when it says something new; when it was checked isn't news.
    @discardableResult
    public func publish(projects: [TalkProject]?) async throws -> Bool {
        guard me.role != .off else { return false }
        func plain(_ m: TalkMachine) -> TalkMachine {
            var m = m
            m.lastSeen = .distantPast
            for i in m.projects.indices { m.projects[i].checkedAt = .distantPast }
            return m
        }
        let known = state.published?.role == me.role ? state.published?.projects ?? [] : []
        let next = TalkMachine(id: me.machine, displayName: me.displayName, role: me.role, lastSeen: now(), projects: me.role == .primary ? projects ?? known : [])
        if let old = state.published, plain(old) == plain(next) { return false }
        try await cloud.save(machine: next)
        state.published = next
        try persist()
        return true
    }

    /// Before sleep there is time for a few projects only: these replace what was known of them, the rest stays.
    public func publish(updating some: [TalkProject]) async throws {
        guard me.role == .primary, let known = state.published?.projects else { return }
        let new = Dictionary(some.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        try await publish(projects: known.map { new[$0.path] ?? $0 } + some.filter { s in !known.contains { $0.path == s.path } })
    }

    var snapshot: State { state } // tests
}
#endif
