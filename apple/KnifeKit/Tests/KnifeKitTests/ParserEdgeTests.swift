import XCTest
@testable import KnifeKit

/// Inputs the chat parsers used to get wrong.
final class ParserEdgeTests: XCTestCase {
    private func user(_ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["type": "user", "uuid": "u", "message": ["role": "user", "content": text]])
        return String(data: data, encoding: .utf8)!
    }

    // only wrapper tags are plumbing; a prompt that merely starts with "<" is the user's
    func testPromptStartingWithAngleBracketIsKept() {
        for prompt in ["<div> will not center, why?", "<3 thanks", "<T> where T: Sendable — explain"] {
            XCTAssertEqual(ChatTranscript.parse(jsonlLines: [user(prompt)]).map(\.text), [prompt])
        }
    }

    func testWrapperTagsStayHidden() {
        for wrapper in ["<task-notification>\n<task-id>a</task-id>", "<local-command-stdout>ok</local-command-stdout>",
                        "<local-command-caveat>Caveat: …</local-command-caveat>", "<bash-input>ls</bash-input>",
                        "<bash-stdout>x</bash-stdout>", "<system-reminder>…</system-reminder>",
                        "<command-message>loop</command-message>", "<environment_context>\n<cwd>/</cwd>",
                        "<pasted_content id=\"1\">x</pasted_content>"] {
            XCTAssertEqual(ChatTranscript.parse(jsonlLines: [user(wrapper)]).count, 0, wrapper)
        }
    }

    // a compaction's summary is a user record, but not something the person said
    func testCompactSummaryIsSkipped() {
        let summary = try! JSONSerialization.data(withJSONObject: [
            "type": "user", "uuid": "c", "isCompactSummary": true, "isVisibleInTranscriptOnly": true,
            "message": ["role": "user", "content": "This session is being continued from a previous conversation that ran out of context."]])
        let msgs = ChatTranscript.parse(jsonlLines: [user("first"), String(data: summary, encoding: .utf8)!, user("go on")])
        XCTAssertEqual(msgs.map(\.text), ["first", "go on"])
        // the flag only counts when it's true
        let plain = try! JSONSerialization.data(withJSONObject: [
            "type": "user", "uuid": "p", "isCompactSummary": false, "message": ["role": "user", "content": "kept"]])
        XCTAssertEqual(ChatTranscript.parse(jsonlLines: [String(data: plain, encoding: .utf8)!]).map(\.text), ["kept"])
    }

    // a fence closes only on a bare fence at least as long as the one that opened it
    func testLongerFenceHoldsAShorterOne() {
        XCTAssertEqual(ChatMarkdown.blocks("````md\n```\ninner\n```\n````\nafter"), [.code(["```", "inner", "```"]), .text("after")])
        XCTAssertEqual(ChatMarkdown.blocks("```markdown\n```bash\nls\n```"), [.code(["```bash", "ls"])])
    }

    // Codex: only the assistant's messages are assistant bubbles
    func testCodexDeveloperMessagesAreNotAssistantBubbles() {
        let line = ##"{"timestamp":"t","type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"<permissions instructions>sandbox"}]}}"##
        XCTAssertEqual(ChatTranscript.parseCodex(jsonlLines: [line]).count, 0)
    }

    // an all-digit owner is not an ssh port
    func testWebURLKeepsNumericOwner() {
        XCTAssertEqual(ProjectRef.webURL(forRemote: "git@github.com:123/repo.git")?.absoluteString, "https://github.com/123/repo")
        XCTAssertEqual(ProjectRef.webURL(forRemote: "ssh://git@github.com:22/o/r.git")?.absoluteString, "https://github.com/o/r")
        XCTAssertEqual(ProjectRef.webURL(forRemote: "ssh://git@github.com/o/r")?.absoluteString, "https://github.com/o/r")
    }

    // agy transcripts extract USER_REQUEST, summarize tool calls, keep assistant replies, and skip system/generic noise
    func testAgyTranscriptParsing() {
        func json(_ obj: [String: Any]) -> String {
            String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!
        }
        let lines = [
            json([
                "step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT",
                "content": "<USER_REQUEST>\nspruce up my airbnb listing\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nlocal time\n</ADDITIONAL_METADATA>"
            ]),
            json([
                "step_index": 1, "source": "USER_EXPLICIT", "type": "USER_INPUT",
                "content": "<CONTEXT_SUMMARY>\nPrevious summary\n</CONTEXT_SUMMARY>"
            ]),
            json([
                "step_index": 2, "source": "MODEL", "type": "PLANNER_RESPONSE",
                "model": "gemini-4-neon-xhigh", "thinking": "private chain of thought",
                "tool_calls": [
                    ["name": "update_steps", "args": ["steps": "[]"]],
                    ["name": "read_file", "args": ["Path": "/Users/me/photos/list.json"]],
                    ["name": "run_command", "args": ["toolSummary": "Check photos", "CommandLine": "ls ~/Downloads"]]
                ]
            ]),
            json(["step_index": 3, "source": "MODEL", "type": "GENERIC", "content": "raw tool stdout"]),
            json(["step_index": 4, "source": "SYSTEM", "type": "SYSTEM_MESSAGE", "content": "background task finished"]),
            json([
                "step_index": 5, "source": "MODEL", "type": "PLANNER_RESPONSE",
                "model": "gemini-4-neon-xhigh",
                "content": "Your listing is updated and live."
            ]),
        ]
        let msgs = ChatTranscript.parseAgy(jsonlLines: lines)
        XCTAssertEqual(msgs.map(\.kind), [.user, .tool, .tool, .assistant])
        XCTAssertEqual(msgs[0].text, "spruce up my airbnb listing")
        XCTAssertEqual(msgs[1].text, "Read · list.json")
        XCTAssertEqual(msgs[1].detail, "/Users/me/photos/list.json")
        XCTAssertEqual(msgs[2].text, "Bash · Check photos")
        XCTAssertEqual(msgs[2].detail, "ls ~/Downloads")
        XCTAssertEqual(msgs[3].text, "Your listing is updated and live.")
        XCTAssertEqual(msgs[3].model, "gemini-4-neon-xhigh")
    }

    func testStyledScreenActivityMetadataRoundTripsAndStaysBackwardsCompatible() {
        let ts = Date(timeIntervalSince1970: 1_796_000_000)
        let data = StyledScreen(lines: [[TermRun(t: "hi")]], lastActivity: ts, dormant: true).encoded()
        let decoded = StyledScreen.decode(data)
        XCTAssertEqual(decoded?.lastActivity, ts)
        XCTAssertEqual(decoded?.dormant, true)

        let legacy = Data(#"{"lines":[[{"t":"old"}]]}"#.utf8)
        let legacyDecoded = StyledScreen.decode(legacy)
        XCTAssertNil(legacyDecoded?.lastActivity)
        XCTAssertNil(legacyDecoded?.dormant)
        XCTAssertEqual(legacyDecoded?.lines.first?.first?.t, "old")
    }
}
