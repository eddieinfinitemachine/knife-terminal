import KnifeKit
import XCTest
@testable import Chief

@MainActor
final class ApprovalTests: XCTestCase {
    private let start = Now().date

    private func approvals(_ s: ChiefStore) -> [TalkMessage] { s.state.messages.values.filter { $0.payload.approved == true } }

    func testApprovedOnlyAfterAuthentication() async {
        let ask = asked(at: start - 10), rig = Rig(state: waiting(ask, now: start))
        rig.gate.says = false
        await rig.store.approve(ask)
        XCTAssertEqual(rig.gate.asked, 1)
        XCTAssertTrue(approvals(rig.store).isEmpty)
        XCTAssertEqual(rig.store.status(rig.store.thread("t")!), .approval)

        rig.gate.says = true
        await rig.store.approve(ask)
        let yes = approvals(rig.store)
        XCTAssertEqual(yes.count, 1)
        XCTAssertEqual(yes[0].replyTo, "a")
        XCTAssertEqual(yes[0].payload.exact, ask.payload.exact)
        XCTAssertFalse(rig.store.status(rig.store.thread("t")!).needsYou)
        await rig.store.approve(ask) // a second tap is the same answer, and isn't asked for again as open
        XCTAssertEqual(approvals(rig.store).count, 1)
    }

    func testNoPasscodeMeansNoApproval() async {
        let ask = asked(at: start - 10), rig = Rig(state: waiting(ask, now: start))
        rig.gate.isSetUp = false
        await rig.store.approve(ask)
        XCTAssertEqual(rig.gate.asked, 0)
        XCTAssertTrue(approvals(rig.store).isEmpty)
        XCTAssertNotNil(rig.store.approvalProblem["a"])
    }

    func testMissingExactTextCantBeApproved() async {
        for exact in [nil, "", "  \n"] as [String?] {
            let ask = asked(exact: exact, at: start - 10), rig = Rig(state: waiting(ask, now: start))
            await rig.store.approve(ask)
            XCTAssertEqual(rig.gate.asked, 0)
            XCTAssertTrue(approvals(rig.store).isEmpty)
        }
    }

    func testTextThatChangesDuringFaceIDIsNotApproved() async {
        let ask = asked(at: start - 10), rig = Rig(state: waiting(ask, now: start))
        var other = ask
        other.payload.exact = "To: someone.else@example.com"
        await rig.cloud.queue([ChiefChanges(threads: [], messages: [other], machines: [], deletedThreadIds: [], full: false, more: false)])
        await rig.store.refresh()
        await rig.store.approve(ask) // the card he tapped still held the old text
        XCTAssertTrue(approvals(rig.store).isEmpty)
        XCTAssertNotNil(rig.store.approvalProblem["a"])
    }

    func testSpeakingTypingAndReplyingNeverApprove() async {
        for words in ["yes", "approve", "send it", "Send Email"] {
            let rig = Rig(hold: 0, state: waiting(asked(at: start - 10), now: start))
            rig.capture.live = words
            await rig.say(.thread("t"))
            let said = rig.store.state.messages.values.first { $0.text == words }
            XCTAssertEqual(said?.kind, .answer)
            XCTAssertEqual(said?.replyTo, "a")
            XCTAssertNil(said?.payload.approved)
            XCTAssertTrue(approvals(rig.store).isEmpty)

            let other = Rig(hold: 0, state: waiting(asked(at: start - 10), now: start))
            await other.store.reply(words, threadId: "t")
            XCTAssertTrue(approvals(other.store).isEmpty)
            XCTAssertEqual(other.gate.asked, 0)
        }
    }

    func testDeclining() {
        let ask = asked(at: start - 10), rig = Rig(state: waiting(ask, now: start))
        rig.store.decline(ask)
        XCTAssertEqual(rig.store.state.messages["a.answer"]?.payload.approved, false)
        rig.store.undo(threadId: "t") // still inside the undo window: the question is open again, no words to fix
        XCTAssertNil(rig.store.state.messages["a.answer"])
        XCTAssertNil(rig.store.draft(.thread("t")))
        XCTAssertEqual(rig.store.status(rig.store.thread("t")!), .approval)
    }

    func testNotificationHasNoApproveAction() {
        let actions = Alerts.categories.flatMap(\.actions).map(\.identifier)
        XCTAssertEqual(Set(actions), [Alerts.openAction, Alerts.replyAction])
        XCTAssertEqual(Alerts.categories.map(\.identifier), ["CHIEF_ALERT"])
    }

    func testButtonsAreVerbs() {
        func words(_ kind: String?, _ title: String) -> (String, String) {
            var m = asked(at: start); m.payload.actionKind = kind; m.payload.approvalTitle = title
            let l = Approval.labels(m); return (l.approve, l.decline)
        }
        XCTAssertTrue(words("send", "Send email to the club") == ("Send Email", "Don’t Send"))
        XCTAssertTrue(words("send", "Post it") == ("Send", "Don’t Send"))
        XCTAssertTrue(words("deploy", "Deploy the site") == ("Deploy", "Don’t Deploy"))
        XCTAssertTrue(words("merge", "Merge") == ("Merge", "Don’t Merge"))
        XCTAssertTrue(words("something new", "x") == ("Allow", "Don’t Allow"))
        XCTAssertTrue(words(nil, "x") == ("Allow", "Don’t Allow"))
    }
}
