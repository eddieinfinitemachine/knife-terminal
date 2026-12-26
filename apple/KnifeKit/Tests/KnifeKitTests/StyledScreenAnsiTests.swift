import XCTest
@testable import KnifeKit

final class StyledScreenAnsiTests: XCTestCase {
    func testRunsBecomeSGR() {
        let screen = StyledScreen(lines: [
            [TermRun(t: "ab", f: 1, s: StyledScreen.styleBold), TermRun(t: "c")],
            [],
            [TermRun(t: "x", g: StyledScreen.trueColorFlag | 0x10_20_30)],
        ])
        let out = screen.ansi()
        XCTAssertTrue(out.hasPrefix("\u{1b}[?7l\u{1b}[H\u{1b}[2K\u{1b}[0;1;38;5;1mab\u{1b}[0mc\u{1b}[0m\r\n"))
        XCTAssertTrue(out.contains("\r\n\u{1b}[2K\u{1b}[0m\r\n"))          // the empty line is still cleared
        XCTAssertTrue(out.contains("\u{1b}[0;48;2;16;32;48mx"))
        XCTAssertTrue(out.hasSuffix("\u{1b}[0m\u{1b}[J\u{1b}[?25l")) // no cursor sent: none shown
    }

    func testCursorGoesWhereTheHostHasIt() {
        let lines = [[TermRun(t: "❯ hi")], [TermRun(t: "──")], [TermRun(t: "footer")]]
        func tail(_ c: [Int]) -> String { StyledScreen(lines: lines, cursor: c).ansi().components(separatedBy: "\u{1b}[J").last! }
        XCTAssertEqual(tail([4, 0]), "\u{1b}[2A\u{1b}[5G\u{1b}[?25h")
        XCTAssertEqual(tail([0, 2]), "\u{1b}[1G\u{1b}[?25h")
        XCTAssertEqual(tail([0, 4]), "\r\n\r\n\u{1b}[1G\u{1b}[?25h") // below the last line with text
        let old = StyledScreen.decode(Data(#"{"lines":[[{"t":"a"}]]}"#.utf8)) // a host that sends no cursor
        XCTAssertEqual(old?.lines.count, 1); XCTAssertNil(old?.cursor)
        XCTAssertNil(old?.scrollback); XCTAssertNil(old?.altScreen)
        XCTAssertEqual(old?.allLines.count, 1)
    }

    func testScrollbackAndAltScreenRoundTripAndPreserveAnsiAndUsageBars() {
        let sb: [[TermRun]] = [
            [TermRun(t: "5h ██████████ 99% (1m)")], // stale bar in scrollback must not leak into UsageBar.parse
            [TermRun(t: "earlier line 1")],
            [TermRun(t: "earlier line 2")],
        ]
        let live: [[TermRun]] = [
            [TermRun(t: "live row 0")],
            [TermRun(t: "5h ██░░░░░░░░ 20% (4h)")],
        ]
        let screen = StyledScreen(lines: live, cursor: [2, 0], scrollback: sb, altScreen: false)
        let data = screen.encoded()
        let decoded = StyledScreen.decode(data)
        XCTAssertEqual(decoded?.scrollback?.count, 3)
        XCTAssertEqual(decoded?.lines.count, 2)
        XCTAssertEqual(decoded?.allLines.count, 5)
        XCTAssertEqual(decoded?.allLines.first?.first?.t, "5h ██████████ 99% (1m)")
        XCTAssertEqual(decoded?.allLines.last?.first?.t, "5h ██░░░░░░░░ 20% (4h)")
        XCTAssertEqual(decoded?.altScreen, false)

        // ansi() must only render viewport `lines` so guest Macs never duplicate scrollback or offset cursor
        let ansi = decoded!.ansi()
        XCTAssertFalse(ansi.contains("earlier line 1"))
        XCTAssertTrue(ansi.contains("live row 0"))

        // UsageBar.parse must read only live viewport `lines`
        let bars = UsageBar.parse(data)
        XCTAssertEqual(bars.count, 1)
        XCTAssertEqual(bars.first?.pct, 20)
    }

    func testBoundedScrollbackCapsLinesBytesAndTrimsLeadingBlanks() {
        let raw: [[TermRun]] = [
            [],
            [TermRun(t: "   ")],
            [TermRun(t: "oldest")],
            [TermRun(t: "middle")],
            [],
            [TermRun(t: "newest")],
            [], // trailing blank right above viewport should stay
        ]
        let kept = StyledScreen.boundedScrollback(raw, maxLines: 10, maxBytes: 10_000)
        XCTAssertEqual(kept?.count, 5)
        XCTAssertEqual(kept?.first?.first?.t, "oldest")
        XCTAssertEqual(kept?.last, [])

        // Line cap keeps the newest lines
        let cappedLines = StyledScreen.boundedScrollback(raw, maxLines: 2, maxBytes: 10_000)
        XCTAssertEqual(cappedLines?.count, 2)
        XCTAssertEqual(cappedLines?.first?.first?.t, "newest")

        // Byte cap keeps the newest lines within budget
        let longLines = (0..<50).map { i in [TermRun(t: "line-\(i)-" + String(repeating: "x", count: 80))] }
        let cappedBytes = StyledScreen.boundedScrollback(longLines, maxLines: 100, maxBytes: 500)
        XCTAssertNotNil(cappedBytes)
        XCTAssertLessThan(cappedBytes!.count, 10)
        XCTAssertTrue(cappedBytes!.last!.first!.t.hasPrefix("line-49-"))

        // All blank scrollback collapses to nil
        XCTAssertNil(StyledScreen.boundedScrollback([[], [TermRun(t: "  ")]], maxLines: 10, maxBytes: 1000))
    }
}
