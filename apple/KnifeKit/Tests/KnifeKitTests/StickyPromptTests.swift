import XCTest
@testable import KnifeKit

/// Rows as Claude Code 2.1.358 draws them in fullscreen.
final class StickyPromptTests: XCTestCase {
    private let box = ["", "────────────", "❯ ", "────────────", "  ⏵⏵ auto mode on"]

    private func off(_ rows: [String], top: Int = 0, live: Range<Int>? = nil, latest: String? = nil) -> Bool {
        StickyPrompt.isOffTop(count: rows.count, top: top, live: live ?? 0..<rows.count, latest: latest,
                              first: { rows[$0].first ?? " " }, text: { rows[$0] })
    }

    func testPinnedOnlyOncePushedOff() {
        XCTAssertFalse(off(["❯ fix the footer", "", "⏺ On it."] + box))
        XCTAssertTrue(off(["", "  tail of a long reply", "✻ Brewed for 4s"] + box))
    }

    func testWhatYouAreTypingIsNotAPrompt() {
        XCTAssertTrue(off(["⏺ Yes, done.", "", "────────────", "❯ fix the footer again", "────────────"], latest: "yes"))
    }

    func testClaudesOwnPinnedRowWins() {
        XCTAssertFalse(off(["❯ how do i pull down my session", "  where it left off.", "", "✻ Churned for 5s"] + box))
    }

    func testAPasteCountsThoughItsWordsDiffer() {
        XCTAssertFalse(off(["❯ [Pasted text #1 +40 lines]", "", "⏺ Reading."] + box, latest: "Traceback (most recent call last)"))
    }

    func testAMenusPickIsNotAPromptButANumberedPromptIs() {
        let menu = ["  reply", "────────────", " Pick a color", "", "❯ 1. Red", "  2. Green"]
        XCTAssertTrue(off(menu, latest: "make it red"))
        XCTAssertFalse(off(["❯ 1. fix the footer", "  2. ship it", "⏺ Both."] + box, latest: "1. fix the footer\n2. ship it"))
    }

    func testNothingOverAnEditorClaudeOpened() {
        XCTAssertFalse(off(["one line", "~", "~", "-- INSERT --"]))
    }

    /// Not fullscreen: the chat is the terminal's scrollback.
    func testScrollback() {
        let rows = ["❯ first", "  a", "❯ second", "  b", "  c", "  d"] + box // prompt at 2
        let live = 5..<rows.count
        XCTAssertTrue(off(rows, top: 5, live: live))   // at the bottom
        XCTAssertFalse(off(rows, top: 2, live: live))  // scrolled to it
        XCTAssertFalse(off(rows, top: 0, live: live))  // scrolled above it: it's below, not gone
        XCTAssertTrue(off(["  trimmed away long ago"] + box, top: 0))
    }

    func testLabel() {
        XCTAssertEqual(StickyPrompt.label("  fix\n\n the   footer "), "fix the footer")
    }
}
