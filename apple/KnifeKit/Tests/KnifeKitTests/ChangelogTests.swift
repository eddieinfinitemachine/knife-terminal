import XCTest
@testable import KnifeKit

final class ChangelogTests: XCTestCase {
    private func log(_ rows: [String]...) -> Changelog { Changelog(log: rows.map { $0.joined(separator: "\t") }.joined(separator: "\n")) }

    func testGroupsByPersonNewestFirst() {
        let c = log(["a1", "2026-12-26", "Joseph", "typography panel"], ["b1", "2026-12-26", "Eddie", "chief: a job"],
                    ["a2", "2026-12-25", "Joseph", "new project"], ["c1", "2026-12-24", "Che-Wei", "v1.4.62: reopening"])
        XCTAssertEqual(c.people.map(\.name), ["Joseph", "Eddie", "Che-Wei"])
        XCTAssertEqual(c.people[0].changes.map(\.id), ["a1", "a2"])
    }

    func testLatestChangeDecidesTheOrder() {
        let c = log(["a", "2026-11-01", "Old", "x"], ["b", "2026-12-01", "New", "y"])
        XCTAssertEqual(c.people.map(\.name), ["New", "Old"])
    }

    func testLeavesOutBookkeeping() {
        let c = log(["1", "2026-12-01", "E", "todo: installed"], ["2", "2026-12-01", "E", "Lesson: a build"], ["3", "2026-12-01", "E", "lessons: b"],
                    ["4", "2026-12-01", "E", "appcast: v1.4.31"], ["5", "2026-12-01", "E", "build 1.1.13 for the 1.4.31 release"],
                    ["6", "2026-12-01", "E", "docs: spec"], ["7", "2026-12-01", "E", "todos can be sorted"])
        XCTAssertEqual(c.people.first?.changes.map(\.id), ["7"])
        XCTAssertEqual(log(["1", "2026-12-01", "E", "todo: only this"]).people, [])
    }

    func testVersionIsTakenOffTheText() {
        XCTAssertTrue(Changelog.split("v1.4.43: iPhone Duo — buttons") == ("1.4.43", "iPhone Duo — buttons"))
        XCTAssertTrue(Changelog.split("v1.4.33-eddie: this fork") == ("1.4.33-eddie", "this fork"))
        XCTAssertTrue(Changelog.split("chief: a job") == (nil, "chief: a job"))
        XCTAssertTrue(Changelog.split("v1.2.3: ") == (nil, "v1.2.3: "))
    }

    func testTabsInASubjectAndBrokenLines() {
        XCTAssertEqual(Changelog(log: "a\t2026-12-01\tE\tone\ttwo\nnonsense\n\n").people.first?.changes.map(\.text), ["one\ttwo"])
        XCTAssertEqual(Changelog(log: "").people, [])
    }
}
