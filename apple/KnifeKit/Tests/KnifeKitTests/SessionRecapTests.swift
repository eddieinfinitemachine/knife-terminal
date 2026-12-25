import XCTest
@testable import KnifeKit

final class SessionRecapTests: XCTestCase {
    private func msg(_ id: String, _ kind: ChatMessage.Kind, _ text: String) -> ChatMessage {
        ChatMessage(id: id, kind: kind, text: text)
    }

    func testPromptShape() {
        let p = RecapWriter.prompt(messages: [
            msg("1", .user, "  fix the sign-in  "),
            msg("2", .assistant, "Looking at it."),
            msg("3", .tool, "Bash · Check how the app signs in"),
        ], status: "idle (the agent's turn has ended)")
        XCTAssertEqual(p, """
        Session status: idle (the agent's turn has ended)

        Transcript tail:
        [You] fix the sign-in

        [Agent] Looking at it.

        [Tool] Bash · Check how the app signs in
        """)
        XCTAssertNil(RecapWriter.prompt(messages: [], status: "idle"))
    }

    func testPromptCaps() {
        // one long message is cut to 1500 characters, marked
        let long = RecapWriter.prompt(messages: [msg("1", .assistant, String(repeating: "a", count: 2000))], status: "s")!
        XCTAssertTrue(long.hasSuffix("[Agent] " + String(repeating: "a", count: 1500) + " …"))

        // only the last 40 messages go in
        let many = (0..<50).map { msg("\($0)", .user, "m\($0)") }
        let p = RecapWriter.prompt(messages: many, status: "s")!
        XCTAssertFalse(p.contains("[You] m9\n"))
        XCTAssertTrue(p.contains("Transcript tail:\n[You] m10\n"))
        XCTAssertTrue(p.hasSuffix("[You] m49"))

        // past 12,000 characters the end is kept
        let big = (0..<40).map { msg("\($0)", .assistant, "\($0)" + String(repeating: "x", count: 1400)) }
        let b = RecapWriter.prompt(messages: big, status: "s")!
        let tail = b.components(separatedBy: "Transcript tail:\n")[1]
        XCTAssertEqual(tail.count, 12_000)
        XCTAssertTrue(tail.hasSuffix("39" + String(repeating: "x", count: 1400)))
    }

    func testParse() {
        let clean = RecapWriter.parse(#"{"recap": "Sign-in fixed and pushed.", "waiting": "", "next": ""}"#)
        XCTAssertEqual(clean?.recap, "Sign-in fixed and pushed.")
        XCTAssertEqual(clean?.waiting, "")
        XCTAssertEqual(clean?.next, "")

        let fenced = RecapWriter.parse("```json\n{\"recap\": \"PR open.\", \"waiting\": \"Approve the merge\"}\n```\n")
        XCTAssertEqual(fenced?.recap, "PR open.")
        XCTAssertEqual(fenced?.waiting, "Approve the merge")

        let prose = RecapWriter.parse("Here is the recap:\n{\"recap\": \"Tests\\n  pass.\", \"waiting\": \"Say  which\\naccount\"} Hope that helps!")
        XCTAssertEqual(prose?.recap, "Tests pass.")
        XCTAssertEqual(prose?.waiting, "Say which account")

        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done."}"#)?.waiting, "")
        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done.", "waiting": null}"#)?.waiting, "")
        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done.", "waiting": "None."}"#)?.waiting, "")
        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done.", "waiting": "N/A"}"#)?.waiting, "")
        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done.", "waiting": "nothing!"}"#)?.waiting, "")
        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done.", "waiting": "No reply needed"}"#)?.waiting, "No reply needed")

        let capped = RecapWriter.parse("{\"recap\": \"\(String(repeating: "r", count: 500))\", \"waiting\": \"\(String(repeating: "w", count: 300))\", \"next\": \"\(String(repeating: "n", count: 300))\"}")
        XCTAssertEqual(capped?.recap.count, 400)
        XCTAssertEqual(capped?.waiting.count, 200)
        XCTAssertEqual(capped?.next.count, 200)

        XCTAssertNil(RecapWriter.parse(#"{"recap": "  ", "waiting": "x"}"#))
        XCTAssertNil(RecapWriter.parse(#"{"waiting": "x"}"#))
        XCTAssertNil(RecapWriter.parse("I can't summarise this."))
        XCTAssertNil(RecapWriter.parse("{not json}"))
        XCTAssertNil(RecapWriter.parse("} {"))
        XCTAssertNil(RecapWriter.parse(""))
    }

    func testParseNext() {
        let you = RecapWriter.parse(#"{"recap": "Export ships in build 12.", "waiting": "", "next": "You: test the\n  export on the phone"}"#)
        XCTAssertEqual(you?.next, "You: test the export on the phone")
        XCTAssertEqual(you?.waiting, "")

        let other = RecapWriter.parse(#"{"recap": "Refund requested.", "waiting": "", "next": "Waiting on the vendor's reply"}"#)
        XCTAssertEqual(other?.next, "Waiting on the vendor's reply")

        // an older reply shape, without next, still parses
        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done.", "waiting": "Pick a name"}"#)?.next, "")
        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done.", "next": null}"#)?.next, "")
        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done.", "next": 3}"#)?.next, "")
        // "none" and friends mean empty here too
        for none in ["None.", "none", "N/A", "nothing!", "No"] {
            XCTAssertEqual(RecapWriter.parse("{\"recap\": \"Done.\", \"next\": \"\(none)\"}")?.next, "", none)
        }
        XCTAssertEqual(RecapWriter.parse(#"{"recap": "Done.", "next": "Nothing left but the release notes"}"#)?.next,
                       "Nothing left but the release notes")
    }

    func testSystemPromptAsksForAllThree() {
        XCTAssertTrue(RecapWriter.system.contains(#"{"recap": "...", "waiting": "...", "next": "..."}"#))
        XCTAssertTrue(RecapWriter.system.contains("at most 28 words"))
        XCTAssertTrue(RecapWriter.system.contains(#"start with "You: ""#))
        XCTAssertTrue(RecapWriter.system.contains(#"start with "Waiting on ""#))
    }

    func testIsStale() {
        let r = SessionRecap(recap: "x", waiting: "", lastId: "a", at: Date())
        // nothing to summarise
        XCTAssertFalse(RecapWriter.isStale(nil, lastId: nil, working: false))
        XCTAssertFalse(RecapWriter.isStale(r, lastId: nil, working: false))
        // no recap yet: write one, even mid-turn
        XCTAssertTrue(RecapWriter.isStale(nil, lastId: "a", working: false))
        XCTAssertTrue(RecapWriter.isStale(nil, lastId: "a", working: true))
        // current
        XCTAssertFalse(RecapWriter.isStale(r, lastId: "a", working: false))
        XCTAssertFalse(RecapWriter.isStale(r, lastId: "a", working: true))
        // moved on: kept while working, rewritten once the turn ends
        XCTAssertFalse(RecapWriter.isStale(r, lastId: "b", working: true))
        XCTAssertTrue(RecapWriter.isStale(r, lastId: "b", working: false))
    }

    func testRecapRoundTrips() throws {
        let r = SessionRecap(recap: "x", waiting: "y", next: "You: n", lastId: "z", at: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(try JSONDecoder().decode(SessionRecap.self, from: JSONEncoder().encode(r)), r)
    }

    // the cache is disposable: a file written before `next` existed is dropped, not half-read
    func testOldCacheWithoutNextDoesNotDecode() {
        let old = #"{"k": {"recap": "x", "waiting": "", "lastId": "z", "at": 0}}"#
        XCTAssertNil(try? JSONDecoder().decode([String: SessionRecap].self, from: Data(old.utf8)))
    }
}
