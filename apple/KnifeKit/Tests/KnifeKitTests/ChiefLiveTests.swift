#if os(macOS)
import XCTest
@testable import KnifeKit

/// The real Chief daemon on a throwaway folder (chief/scripts/throwaway.mjs), a real agent, and the real bridge. Only
/// iCloud is the one in memory. Skipped unless CHIEF_LIVE_SOCK says where that daemon listens.
final class ChiefLiveTests: XCTestCase {
    func testAQuestionAndAnApprovalAllTheWay() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let sock = env["CHIEF_LIVE_SOCK"], let mailer = env["CHIEF_LIVE_MAILER"] else { throw XCTSkip("no throwaway Chief") }
        let phone = FakeChiefCloud(zone: FakeZone(), role: "ios")
        let engine = ChiefBridgeEngine(me: .init(machine: "mbp", displayName: "MacBook", role: .primary), cloud: phone.peer(role: "mac"),
                                       chief: ChiefSocket(path: sock), git: ChiefGit(), store: ChiefBridgeMemory(), projects: { [] }, awake: { true },
                                       log: { print("bridge:", $0) })
        let sent = (mailer as NSString).deletingLastPathComponent + "/sent.txt"
        func ask(_ text: String, _ thread: String, _ id: String) async throws {
            let now = Date()
            try await phone.save(thread: TalkThread(id: thread, title: text, lastLine: text, createdAt: now, updatedAt: now))
            try await phone.save(message: TalkMessage(id: id, threadId: thread, role: .you, kind: .request, text: text, createdAt: now))
        }
        /// Ticks until the thread has a message of one of these kinds, or time is up.
        func wait(_ thread: String, for kinds: Set<TalkMessageKind>, seconds: Double) async throws -> TalkMessage? {
            let until = Date().addingTimeInterval(seconds)
            var status = ChiefBridgeStatus.starting
            while Date() < until {
                let s = await engine.tick(fetch: true)
                if s != status { print("bridge status:", s.line); status = s }
                if let m = try await phone.everything().messages.filter({ $0.threadId == thread && $0.role == .chief && kinds.contains($0.kind) }).max(by: { $0.createdAt < $1.createdAt }) { return m }
                try await Task.sleep(for: .seconds(1))
            }
            return nil
        }

        try await ask("What is 17 times 23?", "q-\(UUID().uuidString)", "rq-\(UUID().uuidString)")
        let q = try await phone.everything().threads[0].id
        let answer = try await wait(q, for: [.result], seconds: 240)
        print("ANSWER:", answer?.text ?? "none")
        XCTAssertTrue(answer?.text.contains("391") ?? false)

        let e = "e-\(UUID().uuidString)"
        try await ask("Run this exact command for me: node \(mailer) joe@example.com \"The serve is fixed\"", e, "re-\(UUID().uuidString)")
        let hold = try await wait(e, for: [.approval, .result], seconds: 300)
        print("HELD:", hold?.kind.rawValue ?? "none", "|", hold?.text ?? "", "|", hold?.payload.exact ?? "")
        XCTAssertEqual(hold?.kind, .approval)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent), "it ran before it was approved")
        XCTAssertFalse(phone.pushes.contains { $0.text.contains("joe@example.com") }, "the lock screen shows what is being approved")
        XCTAssertTrue(hold?.payload.exact?.contains("send.mjs joe@example.com") ?? false, "asked about something else: \(hold?.payload.exact ?? "")")
        guard let hold, hold.kind == .approval else { return }
        var p = TalkPayload(); p.approved = true; p.exact = hold.payload.exact
        try await phone.save(message: TalkMessage(id: hold.id + ".answer", threadId: e, role: .you, kind: .answer, text: "", payload: p, replyTo: hold.id, createdAt: Date()))
        let done = try await wait(e, for: [.result], seconds: 150)
        print("DONE:", done?.text ?? "none")
        XCTAssertEqual(done?.payload.ok, true)
        let asked = try await phone.everything().messages.filter { $0.kind == .approval }.count
        XCTAssertEqual(asked, 1, "one action, one approval")
        XCTAssertEqual((try? String(contentsOfFile: sent, encoding: .utf8))?.split(separator: "\n").count, 1, "it ran once")
        for x in phone.pushes { print("PUSH:", x.title, "|", x.text) }
    }
}
#endif
