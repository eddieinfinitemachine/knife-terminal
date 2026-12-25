import KnifeKit
import XCTest
@testable import Chief

/// The fake store with a switch for failing and a log of what was saved.
actor TestCloud: ChiefCloudStore {
    private let base = FakeChiefCloud()
    private(set) var saved: [String] = []
    private(set) var messages: [TalkMessage] = []
    private(set) var threads: [TalkThread] = []
    private var failing = false, account = true
    private var pages: [ChiefChanges] = []
    struct Down: Error {}

    func setFailing(_ f: Bool) { failing = f }
    func setAccount(_ a: Bool) { account = a }
    func queue(_ p: [ChiefChanges]) { pages = p }

    func accountAvailable() async -> Bool { account }
    func prepare() async throws { if failing { throw Down() } }
    func setPushAlerts(_ on: Bool) async throws { if failing { throw Down() }; saved.append("alerts \(on)") }
    func changes() async throws -> ChiefChanges { pages.first ?? ChiefChanges(threads: [], messages: [], machines: [], deletedThreadIds: [], full: false, more: false) }
    func commit(_ changes: ChiefChanges) async { if !pages.isEmpty { pages.removeFirst() }; saved.append("commit") }
    func save(thread: TalkThread) async throws { if failing { throw Down() }; saved.append("thread \(thread.id)"); threads.append(thread) }
    func save(message: TalkMessage) async throws { if failing { throw Down() }; saved.append("message \(message.id)"); messages.append(message) }
    func claim(message: TalkMessage, machine: String) async throws -> Bool { false }
    func releaseClaim(message: TalkMessage) async throws {}
    func save(machine: TalkMachine) async throws {}
    func postAlert(thread: TalkThread, kind: TalkAlertKind, text: String) async throws {}
    func delete(threadId: String) async throws {}
}

@MainActor
final class TestCapture: VoiceCapture {
    var live: String? = "fix the crash"
    var fromFile: Result<String, Error> = .failure(CaptureError.speechUnavailable)
    var startError: Error?
    var level: Float = 0.8
    var events = CaptureEvents()
    var vocabulary: [String] = []
    private(set) var stops = 0

    func start(to file: URL, vocabulary: [String], events: CaptureEvents) async throws {
        if let startError { throw startError }
        self.events = events; self.vocabulary = vocabulary
        try Data([1]).write(to: file)
        events.level(level)
    }
    func stop() async -> String? { stops += 1; return live }
    func transcribe(_ file: URL, vocabulary: [String]) async throws -> String { try fromFile.get() }
    func prepare() async {}
}

@MainActor
final class TestGate: ApprovalGate {
    var isSetUp = true, says = true
    private(set) var asked = 0
    var during: () -> Void = {}
    func check(reason: String) async -> Bool { asked += 1; during(); return says }
}

final class Now { var date = Date(timeIntervalSince1970: 1_800_000_000) }

@MainActor
struct Rig {
    let cloud = TestCloud(), capture = TestCapture(), gate = TestGate(), now = Now()
    let disk: Disk
    let store: ChiefStore

    init(hold: TimeInterval = 5, folder: URL? = nil, state: SavedState? = nil) {
        disk = Disk(folder: folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("chief-" + UUID().uuidString))
        disk.prepare()
        if let state { disk.save(state) }
        let now = now
        store = ChiefStore(cloud: cloud, disk: disk, capture: capture, gate: gate,
                           alerts: Alerts(center: QuietNotifications(), defaults: UserDefaults(suiteName: "chief-tests")!), hold: hold, clock: { now.date })
    }

    var recordings: [String] { (try? FileManager.default.contentsOfDirectory(atPath: disk.recordings.path)) ?? [] }
    func pass(_ s: TimeInterval) { now.date += s }
    func say(_ target: Target? = nil) async {
        if let id = target?.threadId { store.open(thread: id) }
        await store.talk.start(target ?? .new)
        await store.talk.finish()
    }
}

func asked(_ id: String = "a", thread: String = "t", kind: TalkMessageKind = .approval, exact: String? = "To: x@example.com\n\nHello", at: Date) -> TalkMessage {
    var p = TalkPayload()
    p.approvalTitle = "Send email to the club"; p.actionKind = "send"; p.exact = exact
    if kind == .question { p = TalkPayload(); p.choices = ["One", "Two"] }
    return TalkMessage(id: id, threadId: thread, role: .chief, kind: kind, text: "Ready", payload: p, createdAt: at)
}

/// A thread waiting on `ask`.
func waiting(_ ask: TalkMessage, now: Date) -> SavedState {
    var s = SavedState()
    s.threads["t"] = TalkThread(id: "t", title: "T", state: .needsYou, machine: "book", createdAt: now - 100, updatedAt: ask.createdAt)
    s.messages["r"] = TalkMessage(id: "r", threadId: "t", role: .you, kind: .request, text: "Write to the club", createdAt: now - 100, claimedBy: "book")
    s.messages[ask.id] = ask
    s.machines["book"] = TalkMachine(id: "book", displayName: "MacBook", role: .primary, lastSeen: now, projects: [])
    return s
}
