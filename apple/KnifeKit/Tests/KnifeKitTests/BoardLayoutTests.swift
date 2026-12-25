import XCTest
@testable import KnifeKit

final class BoardLayoutTests: XCTestCase {
    private typealias C = BoardLayout.Card

    func testSection() {
        XCTAssertEqual(BoardSection.of(needsInput: true, ask: false, working: true), .waiting)   // a prompt wins over working
        XCTAssertEqual(BoardSection.of(needsInput: false, ask: true, working: false), .waiting)
        XCTAssertEqual(BoardSection.of(needsInput: false, ask: false, working: true), .working)
        XCTAssertEqual(BoardSection.of(needsInput: false, ask: false, working: false), .finished)
        XCTAssertEqual(BoardSection.allCases, [.waiting, .working, .finished])
    }

    func testCurrentAsk() {
        XCTAssertEqual(BoardLayout.currentAsk(waiting: "Pick one", current: true, working: false), "Pick one")
        XCTAssertNil(BoardLayout.currentAsk(waiting: "Pick one", current: false, working: false))  // the agent has moved on
        XCTAssertNil(BoardLayout.currentAsk(waiting: "Pick one", current: true, working: true))    // and is at it again
        XCTAssertNil(BoardLayout.currentAsk(waiting: "", current: true, working: false))
        XCTAssertNil(BoardLayout.currentAsk(waiting: nil, current: true, working: false))
    }

    func testArrangeKeepsSidebarOrderUnreadFirstInFinished() {
        let a = BoardLayout.arrange([
            C(id: 1, section: .finished), C(id: 2, section: .working), C(id: 3, section: .finished, unread: true),
            C(id: 4, section: .waiting), C(id: 5, section: .finished), C(id: 6, section: .finished, unread: true),
            C(id: 7, section: .working, unread: true),   // unread only reorders finished
            C(id: 8, section: .waiting),
        ])
        XCTAssertEqual(a, [.waiting: [4, 8], .working: [2, 7], .finished: [3, 6, 1, 5]])
        XCTAssertEqual(BoardLayout.arrange([]), [:])
        XCTAssertNil(BoardLayout.arrange([C(id: 1, section: .working)])[.finished])   // empty sections are absent
    }

    func testFrozenHoldsPlacesDropsGoneAppendsNew() {
        let froze: BoardLayout.Arrangement = [.waiting: [1, 2], .working: [3, 4], .finished: [5, 6]]
        // 1 finished, 3 now waits, 6 closed, 7 and 8 opened since
        let live: BoardLayout.Arrangement = [.waiting: [3, 2, 8], .working: [4, 7], .finished: [1, 5]]
        XCTAssertEqual(BoardLayout.frozen(froze, live: live),
                       [.waiting: [1, 2, 8], .working: [3, 4, 7], .finished: [5]])
        // nothing changed: the frozen one is the live one
        XCTAssertEqual(BoardLayout.frozen(live, live: live), live)
        // a section that empties out goes
        XCTAssertEqual(BoardLayout.frozen([.waiting: [9]], live: [.working: [1]]), [.working: [1]])
    }

    func testMoved() {
        let live: BoardLayout.Arrangement = [.waiting: [3, 2], .working: [4], .finished: [1, 5]]
        XCTAssertEqual(BoardLayout.moved(shown: live, live: live), 0)
        // 1 and 3 changed section
        XCTAssertEqual(BoardLayout.moved(shown: [.waiting: [1, 2], .working: [3, 4], .finished: [5]], live: live), 2)
        // one card going to the front of a section is one move, not a shift of all the rest
        XCTAssertEqual(BoardLayout.moved(shown: [.finished: [1, 2, 3, 4, 5]], live: [.finished: [5, 1, 2, 3, 4]]), 1)
        XCTAssertEqual(BoardLayout.moved(shown: [.finished: [1, 2, 3]], live: [.finished: [3, 2, 1]]), 2)
        // gone cards don't count; new ones appended where live has them elsewhere do
        XCTAssertEqual(BoardLayout.moved(shown: [.working: [9, 4]], live: [.working: [4]]), 0)
        XCTAssertEqual(BoardLayout.moved(shown: [.working: [4, 7]], live: [.working: [7, 4]]), 1)
    }

    func testAge() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(BoardLayout.age(now, now: now), "now")
        XCTAssertEqual(BoardLayout.age(now.addingTimeInterval(-59), now: now), "now")
        XCTAssertEqual(BoardLayout.age(now.addingTimeInterval(30), now: now), "now")   // a clock ahead of us
        XCTAssertEqual(BoardLayout.age(now.addingTimeInterval(-60), now: now), "1m")
        XCTAssertEqual(BoardLayout.age(now.addingTimeInterval(-4 * 60 - 59), now: now), "4m")
        XCTAssertEqual(BoardLayout.age(now.addingTimeInterval(-3599), now: now), "59m")
        XCTAssertEqual(BoardLayout.age(now.addingTimeInterval(-2 * 3600), now: now), "2h")
        XCTAssertEqual(BoardLayout.age(now.addingTimeInterval(-86_399), now: now), "23h")
        XCTAssertEqual(BoardLayout.age(now.addingTimeInterval(-3 * 86_400 - 5), now: now), "3d")
    }
}
