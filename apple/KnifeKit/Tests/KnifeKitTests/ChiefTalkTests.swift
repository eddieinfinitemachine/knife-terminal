import XCTest
@testable import KnifeKit

final class ChiefTalkTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func msg(_ kind: TalkMessageKind = .request, age: TimeInterval, claimed: String? = nil) -> TalkMessage {
        TalkMessage(threadId: "t", role: .you, kind: kind, text: "x", createdAt: now.addingTimeInterval(-age), claimedBy: claimed)
    }
    func may(_ m: TalkMessage, _ t: TalkThread?, _ role: TalkMachineRole, me: String = "mini") -> Bool {
        TalkClaim.mayClaim(m, thread: t, me: me, role: role, now: now)
    }
    func testPrimaryTakesAtOnceBackupWaits() {
        let t = TalkThread(title: "t")
        XCTAssertTrue(may(msg(age: 0), t, .primary, me: "mbp"))
        XCTAssertFalse(may(msg(age: 59), t, .backup))
        XCTAssertTrue(may(msg(age: 60), t, .backup))
        XCTAssertFalse(may(msg(age: 600), t, .off))
        XCTAssertFalse(may(msg(age: 600, claimed: "mbp"), t, .backup))
    }
    func testThreadsStayWithTheirMac() {
        var t = TalkThread(title: "t", state: .working, machine: "mini")
        XCTAssertTrue(may(msg(age: 0), t, .backup))
        XCTAssertFalse(may(msg(age: 0), t, .primary, me: "mbp"))
        t.machine = "mbp"
        XCTAssertFalse(may(msg(.answer, age: 600), t, .backup))
        t.state = .waiting; t.machine = "mini"
        XCTAssertTrue(may(msg(age: 0), t, .primary, me: "mbp"))
        t.machine = nil
        XCTAssertFalse(may(msg(age: 600), t, .backup))
    }
    func testBackupOnlyRunsWhatItHasInFull() {
        func p(_ r: String?, _ d: Int, _ u: Int) -> TalkProject {
            TalkProject(name: "p", path: "/p", remote: r, branch: "main", head: "a", dirty: d, unpushed: u, checkedAt: now)
        }
        XCTAssertEqual(TalkClaim.backupPlan(projectInvolved: false, primaryView: nil, localRemote: nil), .run)
        XCTAssertEqual(TalkClaim.backupPlan(projectInvolved: true, primaryView: p("r", 0, 0), localRemote: "r"), .run)
        XCTAssertEqual(TalkClaim.backupPlan(projectInvolved: true, primaryView: p("r", 2, 0), localRemote: "r"), .ask(canUseGitHub: true))
        XCTAssertEqual(TalkClaim.backupPlan(projectInvolved: true, primaryView: p("r", 0, 1), localRemote: "r"), .ask(canUseGitHub: true))
        XCTAssertEqual(TalkClaim.backupPlan(projectInvolved: true, primaryView: p(nil, 0, 0), localRemote: nil), .ask(canUseGitHub: false))
        XCTAssertEqual(TalkClaim.backupPlan(projectInvolved: true, primaryView: nil, localRemote: "r"), .ask(canUseGitHub: true))
    }
    func testStall() {
        var t = TalkThread(title: "t", state: .working, leaseUntil: now.addingTimeInterval(-1))
        XCTAssertTrue(t.isStalled(now: now)); t.state = .done; XCTAssertFalse(t.isStalled(now: now))
    }
}
