#if DEBUG
import KnifeKit
import SwiftUI
import UIKit

/// `-ChiefDemo <scene>`: the app on invented data, for looking at every state. Never touches iCloud, the microphone or
/// notifications, and keeps its files in a temporary folder.
enum DemoScene: String, CaseIterable {
    case empty, home, recording, sending, draft, nowords
    case threads, working, question, approval, result, stalled, failed, offline

    static func parse(_ arguments: [String]) -> DemoScene? {
        guard let i = arguments.firstIndex(of: "-ChiefDemo"), arguments.indices.contains(i + 1) else { return nil }
        return DemoScene(rawValue: arguments[i + 1])
    }
    static let current = parse(ProcessInfo.processInfo.arguments)

    @MainActor
    func makeStore() -> ChiefStore {
        let disk = Disk(folder: FileManager.default.temporaryDirectory.appendingPathComponent("ChiefDemo-\(rawValue)", isDirectory: true))
        try? FileManager.default.removeItem(at: disk.folder)
        disk.prepare()
        let state = DemoData.state(for: self, now: Date(), images: disk.images)
        disk.save(state)
        let cloud = DemoCloud(seed: state)
        let store = ChiefStore(cloud: cloud, disk: disk, capture: DemoCapture(), gate: DemoGate(), alerts: Alerts(center: QuietNotifications(), defaults: .init(suiteName: "ChiefDemo")!),
                               hold: self == .sending ? 3600 : ChiefStore.undoWindow)
        switch self {
        case .recording: store.startTalking()
        case .sending: store.send("Add a rest timer to the drills screen in tennis ios, and make it buzz when it’s done.", to: .new)
        case .threads: store.openThreads()
        case .offline: store.setOnline(false); store.open(thread: "offline")
        case .working, .question, .approval, .result, .stalled, .failed: store.open(thread: rawValue)
        default: break
        }
        return store
    }
}

/// The fake store, filled through the same calls a Mac makes.
actor DemoCloud: ChiefCloudStore {
    private let base = FakeChiefCloud()
    private let seed: SavedState
    init(seed: SavedState) { self.seed = seed }
    func accountAvailable() async -> Bool { true }
    func prepare() async throws {
        try await base.prepare()
        for m in seed.machines.values { try await base.save(machine: m) }
        let unsent = Set(seed.outbox.map(\.id))
        for t in seed.threads.values { try await base.save(thread: t) }
        for m in seed.messages.values where !unsent.contains(m.id) { try await base.save(message: m) }
    }
    func setPushAlerts(_ on: Bool) async throws {}
    func changes() async throws -> ChiefChanges { try await base.changes() }
    func commit(_ changes: ChiefChanges) async { await base.commit(changes) }
    func save(thread: TalkThread) async throws { try await base.save(thread: thread) }
    func save(message: TalkMessage) async throws { try await base.save(message: message) }
    func claim(message: TalkMessage, machine: String) async throws -> Bool { try await base.claim(message: message, machine: machine) }
    func releaseClaim(message: TalkMessage) async throws { try await base.releaseClaim(message: message) }
    func save(machine: TalkMachine) async throws { try await base.save(machine: machine) }
    func postAlert(thread: TalkThread, kind: TalkAlertKind, text: String) async throws {}
    func delete(threadId: String) async throws { try await base.delete(threadId: threadId) }
}

/// Says yes, so the approval card can be looked at. Only ever paired with `DemoCloud`.
struct DemoGate: ApprovalGate {
    var isSetUp: Bool { true }
    func check(reason: String) async -> Bool { true }
}

@MainActor
final class DemoCapture: VoiceCapture {
    static let said = "On the coach screen in tennis ios, the app crashes when I tap a drill with no video. Fix that, and "
    static let tail = "show a plain note instead"
    private var timer: Task<Void, Never>?
    func start(to file: URL, vocabulary: [String], events: CaptureEvents) async throws {
        try Data([0]).write(to: file)
        events.words(Self.said, Self.tail)
        timer = Task { @MainActor in
            var i = 0.0
            while !Task.isCancelled { i += 0.35; events.level(Float(0.45 + 0.3 * sin(i))); try? await Task.sleep(for: .milliseconds(90)) }
        }
    }
    func stop() async -> String? { timer?.cancel(); return Self.said + Self.tail }
    func transcribe(_ file: URL, vocabulary: [String]) async throws -> String { throw CaptureError.speechUnavailable }
    func prepare() async {}
}

/// Invented projects, addresses and work.
enum DemoData {
    static func state(for scene: DemoScene, now: Date, images: URL) -> SavedState {
        var s = SavedState()
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func project(_ name: String, dirty: Int = 0) -> TalkProject {
            TalkProject(name: name, path: "/Code/\(name)", remote: "github.com/example/\(name)", branch: "main", head: "a1b2c3d", dirty: dirty, unpushed: 0, checkedAt: ago(1))
        }
        s.machines["book"] = TalkMachine(id: "book", displayName: "MacBook", role: .primary, lastSeen: ago(0.4),
                                         projects: [project("tennis-ios", dirty: 3), project("trail-notes"), project("recipe-box"), project("garden-site")])
        s.machines["mini"] = TalkMachine(id: "mini", displayName: "HQ mini", role: .backup, lastSeen: ago(1), projects: [project("garden-site")])
        guard scene != .empty else { return s }

        func thread(_ id: String, _ title: String, _ state: TalkThreadState, _ project: String?, _ runtime: String? = "claude", at minutes: Double,
                    lease: Double? = nil, machine: String? = "book", _ messages: [(TalkRole, TalkMessageKind, String, (inout TalkMessage) -> Void)]) {
            var last = ""
            for (i, m) in messages.enumerated() {
                var out = TalkMessage(id: "\(id)-\(i)", threadId: id, role: m.0, kind: m.1, text: m.2,
                                      createdAt: ago(minutes + Double(messages.count - 1 - i) * 1.5), claimedBy: m.0 == .you ? machine : nil)
                m.3(&out)
                s.messages[out.id] = out
                last = out.text
            }
            s.threads[id] = TalkThread(id: id, title: title, state: state, projectName: project, projectPath: project.map { "/Code/\($0)" }, runtime: runtime,
                                       kind: project == nil ? "question" : "code", machine: machine, leaseUntil: lease.map { now.addingTimeInterval($0 * 60) },
                                       lastLine: last, createdAt: ago(minutes + 10), updatedAt: ago(minutes))
        }
        let plain: (inout TalkMessage) -> Void = { _ in }

        thread("question", "Shorter onboarding", .needsYou, "trail-notes", at: 4, lease: 4, [
            (.you, .request, "Make the first run of trail notes shorter. It asks for too much before you see a map.", plain),
            (.chief, .started, "Started on trail-notes with Claude", plain),
            (.chief, .question, "I can cut it to one screen, or drop it and ask for location when the map first needs it. Which do you want?", {
                $0.payload.choices = ["One screen", "Drop it"]
            }),
        ])
        thread("approval", "Reply to the court booking", .needsYou, nil, at: 9, lease: 4, [
            (.you, .request, "Tell the club we want the two outdoor courts on Saturday morning, nine to eleven, and ask if they have a ball machine.", plain),
            (.chief, .progress, "Found their last email", plain),
            (.chief, .approval, "The reply is ready.", {
                $0.payload.approvalTitle = "Send email to the tennis club"
                $0.payload.actionKind = "send"
                $0.payload.exact = """
                To: bookings@club.example
                Subject: Re: Saturday courts

                Hello,

                We’d like both outdoor courts this Saturday, 9 to 11 in the morning, for six players.

                Do you have a ball machine we could use for the first hour? If there is a charge for it, please add it to the booking.

                Thank you
                """
            }),
        ])
        thread("working", "Crash on the coach screen", .working, "tennis-ios", at: 0.3, lease: 5, [
            (.you, .request, "On the coach screen in tennis ios, the app crashes when I tap a drill with no video. Fix that, and show a plain note instead.", plain),
            (.chief, .started, "Started on tennis-ios with Claude", plain),
            (.chief, .progress, "Found the crash in the drill player", plain),
            (.chief, .progress, "Running the tests on the fix", plain),
        ])
        if scene == .stalled {
            thread("stalled", "Offline maps", .working, "trail-notes", "codex", at: 26, lease: -20, [
                (.you, .request, "Let people save a map for offline use, from the map’s own menu.", plain),
                (.chief, .started, "Started on trail-notes with Codex", plain),
                (.chief, .progress, "Writing the download screen", plain),
            ])
        }
        if scene == .failed {
            thread("failed", "New photos on the garden site", .failed, "garden-site", at: 14, [
                (.you, .request, "Put the new greenhouse photos on the garden site.", plain),
                (.chief, .result, "The photos aren’t in the shared folder yet, so nothing was changed. Add them to “Greenhouse”, then try again.", { $0.payload.ok = false }),
            ])
        }
        thread("result", "Print view for recipes", .done, "recipe-box", "agy", at: 55, [
            (.you, .request, "Recipes should print on one page, without the photos. Show me how it looks.", plain),
            (.chief, .started, "Started on recipe-box with Antigravity", plain),
            (.chief, .result, "Recipes now print on one page with no photos. Long ones shrink a little to fit, and I checked the ten longest.", {
                $0.payload.ok = true
                $0.payload.links = [TalkLink(title: "Preview the print view", url: "https://preview.example.com/recipe-box/print")]
                $0.imageFile = picture(in: images)
            }),
        ])
        thread("plants", "Which plants need shade", .done, nil, at: 190, machine: "mini", [
            (.you, .request, "Which plants on the garden site are marked for shade?", plain),
            (.chief, .result, "Four: the ferns, both hostas and the hydrangea by the wall.", { $0.payload.ok = true }),
        ])
        thread("icons", "Sharper trail icons", .stopped, "trail-notes", "codex", at: 1_500, [
            (.you, .request, "Redraw the trail icons so they stay sharp on the map.", plain),
            (.you, .command, "You stopped this", { $0.payload.command = "stop" }),
        ])
        if scene == .offline {
            let m = TalkMessage(id: "offline-0", threadId: "offline", role: .you, kind: .request, text: "Remind me what we changed on the garden site last week.", createdAt: ago(3))
            s.threads["offline"] = TalkThread(id: "offline", title: "What changed on the garden site", lastLine: m.text, createdAt: ago(3), updatedAt: ago(3))
            s.messages[m.id] = m
            s.outbox = [OutboxItem(id: m.id, work: .message(newThread: true))]
        }
        if scene == .draft {
            s.drafts[""] = Draft(text: "Move the drills to the top of the coach screen and", audio: ["kept.caf"], reason: .interrupted)
        }
        if scene == .nowords { s.drafts[""] = Draft(text: "", audio: ["kept.caf"], reason: .noWords) }
        return s
    }

    /// A plain page, standing for a screenshot a Mac would send.
    private static func picture(in folder: URL) -> URL? {
        let size = CGSize(width: 900, height: 620)
        let data = UIGraphicsImageRenderer(size: size).pngData { c in
            UIColor(white: 0.93, alpha: 1).setFill(); c.fill(CGRect(origin: .zero, size: size))
            UIColor.white.setFill(); c.fill(CGRect(x: 190, y: 40, width: 520, height: 580))
            func write(_ t: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ weight: UIFont.Weight = .regular) {
                (t as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: UIColor(white: 0.2, alpha: 1)])
            }
            write("Tomato soup", 230, 80, 34, .semibold)
            write("Serves four · 35 minutes", 230, 126, 18)
            for (i, line) in ["1 kg ripe tomatoes", "2 onions", "3 cloves of garlic", "1 litre of stock", "Olive oil, salt, basil"].enumerated() { write(line, 230, 178 + CGFloat(i) * 30, 19) }
            for (i, line) in ["1. Halve the tomatoes and roast them for", "    25 minutes with the garlic.", "2. Soften the onions in the oil.", "3. Add everything to the stock and simmer.", "4. Blend, season, and add the basil."].enumerated() { write(line, 230, 360 + CGFloat(i) * 34, 20) }
        }
        let url = folder.appendingPathComponent("result.png")
        return (try? data.write(to: url)) == nil ? nil : url
    }
}
#endif
