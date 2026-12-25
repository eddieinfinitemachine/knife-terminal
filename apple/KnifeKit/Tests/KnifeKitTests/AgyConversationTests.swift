import XCTest
@testable import KnifeKit

/// Lock paths and rows shaped like the ones agy 1.5.23 leaves in ~/.gemini/antigravity-cli.
final class AgyConversationTests: XCTestCase {
    private let a = "4a374306-0ab0-4d4f-843c-36be133c2ec3"
    private let b = "ed81f39b-b9b4-4fb2-9e67-3865cdad6ea9"
    private let c = "fb030d86-b801-4269-ab2b-9b6ea0022909"

    func testLockPathGivesTheConversationId() {
        XCTAssertEqual(AgyConversation.id(fromLockPath: "/Users/e/.gemini/antigravity-cli/presence/\(a).lock"), a)
        XCTAssertNil(AgyConversation.id(fromLockPath: "/Users/e/.gemini/antigravity-cli/presence/\(a).lck"))
        XCTAssertNil(AgyConversation.id(fromLockPath: "/Users/e/.gemini/antigravity-cli/presence/not-a-uuid.lock"))
        XCTAssertNil(AgyConversation.id(fromLockPath: "/Users/e/.gemini/antigravity-cli/brain/\(a).lock"))
        XCTAssertNil(AgyConversation.id(fromLockPath: "/Users/e/.gemini/antigravity-cli/presence/x/\(a).lock"))
        XCTAssertNil(AgyConversation.id(fromLockPath: "/Users/e/.gemini/antigravity-cli/conversation_summaries.db"))
    }

    func testTopLevelConversationBeatsItsSubAgents() {
        let rows = [
            AgyConversation.Summary(id: b, title: "", parent: a, depth: 1, modified: "2026-12-03 10:00:00+00:00"),
            AgyConversation.Summary(id: a, title: "Screenshot Pasting Issue", modified: "2026-12-03 09:00:00+00:00"),
        ]
        XCTAssertEqual(AgyConversation.pick(ids: [b, a], rows: rows), .init(id: a, title: "Screenshot Pasting Issue"))
    }

    func testNewestTopLevelWinsATie() {
        let rows = [
            AgyConversation.Summary(id: a, title: "Older", modified: "2026-12-02 09:00:00.1+00:00"),
            AgyConversation.Summary(id: b, title: "Newer", modified: "2026-12-03 09:00:00.1+00:00"),
        ]
        XCTAssertEqual(AgyConversation.pick(ids: [a, b], rows: rows)?.id, b)
    }

    func testEmptyTitleIsNoTitle() {
        let rows = [AgyConversation.Summary(id: a, title: "")]
        XCTAssertEqual(AgyConversation.pick(ids: [a], rows: rows), .init(id: a, title: nil))
    }

    func testOnlyOtherRowsAndUnknownIds() {
        // a row for a conversation this agy doesn't hold is ignored
        let other = [AgyConversation.Summary(id: c, title: "Someone else's")]
        XCTAssertEqual(AgyConversation.pick(ids: [a], rows: other), .init(id: a, title: nil)) // not written yet
        XCTAssertNil(AgyConversation.pick(ids: [a, b], rows: other))                       // can't tell which
        XCTAssertNil(AgyConversation.pick(ids: [], rows: other))                           // a fresh agy
    }

    func testOnlySubAgentRowsPointAtTheirConversation() {
        let rows = [AgyConversation.Summary(id: b, title: "", parent: a, depth: 1)]
        XCTAssertEqual(AgyConversation.pick(ids: [b], rows: rows), .init(id: a, title: nil))
    }

    func testRestoreCommand() {
        XCTAssertEqual(AgyConversation.restoreCommand(conversation: a), "agy --conversation \(a)")
        XCTAssertNil(AgyConversation.restoreCommand(conversation: nil))
        XCTAssertNil(AgyConversation.restoreCommand(conversation: "; rm -rf ~"))
        XCTAssertNil(AgyConversation.restoreCommand(conversation: a + " x"))
    }

    func testConversationInCommandRoundTrips() {
        XCTAssertEqual(AgyConversation.conversation(inCommand: AgyConversation.restoreCommand(conversation: a)), a)
        XCTAssertEqual(AgyConversation.conversation(inCommand: "agy -r \(a)"), a)
        XCTAssertEqual(AgyConversation.conversation(inCommand: "agy --resume \(a)"), a)
        XCTAssertEqual(AgyConversation.conversation(inCommand: "agy --conversation=\(a)"), a)
        XCTAssertNil(AgyConversation.conversation(inCommand: "agy -c"))
        XCTAssertNil(AgyConversation.conversation(inCommand: "agy"))
        XCTAssertNil(AgyConversation.conversation(inCommand: "claude --resume \(a)"))
        XCTAssertNil(AgyConversation.conversation(inCommand: nil))
    }
}

/// agy's own run state (conversation_summaries) deciding when an agy tab's turn is really over.
final class AgyRunTests: XCTestCase {
    private typealias R = AgyConversation.Run
    private typealias T = AgyConversation.TabRun
    private typealias S = AgyConversation.Step

    func testRunFromTheRow() {
        let swarm = R(status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: true, runningChildren: 0)
        XCTAssertEqual(swarm.subAgents, 1)          // agy says not fully idle: at least one
        XCTAssertFalse(swarm.fullyIdle)
        XCTAssertEqual(R(status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: true, runningChildren: 3).subAgents, 3)
        XCTAssertEqual(R(status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false, runningChildren: 2).subAgents, 2) // children decide
        let main = R(status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: true, runningChildren: 1)
        XCTAssertEqual(main.subAgents, 0)           // the main turn shows as working
        XCTAssertFalse(main.fullyIdle)
        XCTAssertTrue(R(status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false, runningChildren: 0).fullyIdle)
        XCTAssertTrue(R.gone.fullyIdle)
    }

    func testSubAgentsHoldAPendingFinish() {
        let swarm = R(running: false, notFullyIdle: true, runningChildren: 2)
        // Stop said fullyIdle but children still run: the db holds the finish
        XCTAssertEqual(AgyConversation.step(swarm, T(mainDone: true, finishPending: true, working: true)), S(subAgents: 2, hold: true))
        // already held (Stop said fullyIdle false): just the count
        XCTAssertEqual(AgyConversation.step(swarm, T(mainDone: true, held: true, working: true)), S(subAgents: 2))
        // the finish already went: blue again, nothing to hold
        XCTAssertEqual(AgyConversation.step(swarm, T(mainDone: true)), S(subAgents: 2))
        // no Stop seen: the count only
        XCTAssertEqual(AgyConversation.step(swarm, T()), S(subAgents: 2))
    }

    func testFullyIdleReleasesAHeldFinish() {
        let idle = R(running: false, notFullyIdle: false, runningChildren: 0)
        XCTAssertEqual(AgyConversation.step(idle, T(mainDone: true, held: true, working: true, quiet: 600)), S(finish: true))
        XCTAssertEqual(AgyConversation.step(idle, T(mainDone: true, finishPending: true, working: true)), S())   // its own finish runs
    }

    func testRunningMainChangesNothing() {
        let main = R(running: true, notFullyIdle: false, runningChildren: 0)
        XCTAssertEqual(AgyConversation.step(main, T(working: true, idleSeen: true, quiet: 600)), S())   // a long model call
        XCTAssertEqual(AgyConversation.step(main, T(mainDone: true, held: true, working: true)), S())
    }

    func testStaleWorkingClearsOnlyAfterTwoQuietPasses() {
        let idle = R.gone
        let first = AgyConversation.step(idle, T(working: true, quiet: 45))
        XCTAssertEqual(first, S(idleSeen: true))                                        // one pass isn't enough
        XCTAssertEqual(AgyConversation.step(idle, T(working: true, idleSeen: true, quiet: 45)), S(idleSeen: true, clearStale: true))
        XCTAssertEqual(AgyConversation.step(idle, T(working: true, idleSeen: true, quiet: 10)), S(idleSeen: true))  // a hook too recently
        XCTAssertEqual(AgyConversation.step(idle, T(working: true, idleSeen: true, quiet: 45, lastHookAgy: false)), S(idleSeen: true))
        XCTAssertEqual(AgyConversation.step(idle, T(working: false, idleSeen: true, quiet: 45)), S())  // nothing to clear
    }
}
