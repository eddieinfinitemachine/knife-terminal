import XCTest
@testable import KnifeKit

final class WorkStatusTests: XCTestCase {
    func testOrderAndWords() {
        XCTAssertEqual(WorkStatus.allCases.map(\.rawValue), ["needs", "review", "working", "done", "idle"])
        for s in WorkStatus.allCases { XCTAssertFalse(s.meaning.isEmpty) }
    }

    func testAutomaticTransitionsFromEveryStatus() {
        for s in WorkStatus.allCases {
            XCTAssertEqual(s.after(.turnStarted), .working)    // live work always shows working, over a pick too
            XCTAssertEqual(s.after(.turnFinished), .review)
            XCTAssertEqual(s.after(.needsYou), .needs)
            XCTAssertEqual(s.after(.interrupted), .idle)
        }
    }

    func testManualPickHoldsUntilTheNextAutomaticMove() {
        let picked = WorkStatus.review.after(.picked(.done))
        XCTAssertEqual(picked, .done)
        XCTAssertEqual(picked.after(.turnStarted), .working)
        XCTAssertEqual(WorkStatus.working.after(.picked(.idle)), .idle)
    }

    func testAQuestionWinsOverTheWorkingHookThatBroughtIt() {
        // PreToolUse(AskUserQuestion) is a working hook; the question is applied after it
        XCTAssertEqual(WorkStatus.idle.after(.turnStarted).after(.needsYou), .needs)
        // answering it: the PostToolUse works again
        XCTAssertEqual(WorkStatus.needs.after(.turnStarted), .working)
    }

    func testAttentionHooks() {
        XCTAssertEqual(WorkStatus.Event.attention("permission_prompt"), .needsYou)
        XCTAssertEqual(WorkStatus.Event.attention("elicitation_dialog"), .needsYou)
        XCTAssertEqual(WorkStatus.Event.attention("StopFailure"), .needsYou)
        XCTAssertNil(WorkStatus.Event.attention("idle_prompt"))   // the nag after a finished turn: review stays
        XCTAssertNil(WorkStatus.Event.attention("SessionEnd"))
        XCTAssertNil(WorkStatus.Event.attention("Stop"))          // finishes through turnFinished instead
    }

    func testRestore() {
        XCTAssertEqual(WorkStatus(saved: nil), .idle)          // files written before the field existed
        XCTAssertEqual(WorkStatus(saved: "bogus"), .idle)
        XCTAssertEqual(WorkStatus(saved: "working"), .idle)    // its agent restarts idle
        XCTAssertEqual(WorkStatus(saved: "review"), .review)
        XCTAssertEqual(WorkStatus(saved: "needs"), .needs)
        XCTAssertEqual(WorkStatus(saved: "done"), .done)
        XCTAssertEqual(WorkStatus.working.after(.restored("done")), .done)
        XCTAssertEqual(WorkStatus.done.after(.restored(nil)), .idle)
    }

    func testCodableRoundTrip() throws {
        let data = try JSONEncoder().encode([WorkStatus.review, .done])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"["review","done"]"#)
        XCTAssertEqual(try JSONDecoder().decode([WorkStatus].self, from: data), [.review, .done])
    }
}
