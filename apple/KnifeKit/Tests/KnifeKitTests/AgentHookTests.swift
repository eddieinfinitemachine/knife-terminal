import XCTest
@testable import KnifeKit

/// Payloads as agy 1.5.15 sent them to a workspace hook for one turn with one run_command
/// (scratch paths shortened to /w; ids, field names and values otherwise as captured).
final class AgentHookTests: XCTestCase {
    private let common = ##""artifactDirectoryPath":"/Users/e/.gemini/antigravity-cli/brain/752d1291-b11f-4a0a-8f3c-e3af0832fc96","conversationId":"752d1291-b11f-4a0a-8f3c-e3af0832fc96","cwd":"/w","lastUserInput":"Run the shell command: echo hi","modelName":"gemini-4-neon-high","transcriptPath":"/Users/e/.gemini/antigravity-cli/brain/752d1291-b11f-4a0a-8f3c-e3af0832fc96/.system_generated/logs/transcript_full.jsonl","workspacePaths":["/w"]"##
    private let tool = ##""stepIdx":2,"toolCall":{"args":{"CommandLine":"echo hi","WaitMsBeforeAsync":5000,"toolSummary":"Echo greeting message"},"id":"call_6444077344415633436","name":"run_command"}"##

    private func payload(_ fields: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(("{" + common + "," + fields + "}").utf8)) as! [String: Any]
    }

    func testAgyTurnMapsOntoClaudeEvents() {
        let turn = [
            ##""hookEventName":"SessionStart""##,
            ##""hookEventName":"PreInvocation","initialNumSteps":1,"invocationNum":0"##,
            ##""hookEventName":"PreToolUse","## + tool,
            ##""hookEventName":"PostToolUse","error":"","## + tool,
            ##""hookEventName":"PostInvocation","initialNumSteps":1,"invocationNum":0"##,
            ##""hookEventName":"PreInvocation","initialNumSteps":3,"invocationNum":1"##,
            ##""hookEventName":"PostInvocation","initialNumSteps":3,"invocationNum":1"##,
            ##""continuationActive":false,"error":"","executionNum":0,"fullyIdle":true,"hookEventName":"Stop","terminationReason":"NO_TOOL_CALL""##,
        ]
        let events = turn.map { AgentHook.normalized(payload($0))?["hook_event_name"] as? String }
        XCTAssertEqual(events, [nil, "UserPromptSubmit", "PreToolUse", "PostToolUse", nil, "UserPromptSubmit", nil, "Stop"])
    }

    func testAgyToolEventCarriesToolNameButNoTranscriptOrSession() {
        let h = AgentHook.normalized(payload(##""hookEventName":"PreToolUse","## + tool))!
        XCTAssertEqual(h["tool_name"] as? String, "run_command")
        XCTAssertEqual(h["cwd"] as? String, "/w")
        XCTAssertNil(h["transcript_path"])  // not a Claude transcript: the chat view must not read it
        XCTAssertNil(h["session_id"])       // would be resumed with `claude --resume`
        XCTAssertNil(h["notification_type"])
    }

    func testAgyStopOnErrorIsStopFailure() {
        let h = AgentHook.normalized(payload(##""hookEventName":"Stop","terminationReason":"ERROR","error":"quota exceeded","fullyIdle":true"##))!
        XCTAssertEqual(h["hook_event_name"] as? String, "StopFailure")
        XCTAssertEqual(h["error"] as? String, "quota exceeded")
        let canceled = AgentHook.normalized(payload(##""hookEventName":"Stop","terminationReason":"USER_CANCELED","error":"""##))!
        XCTAssertEqual(canceled["hook_event_name"] as? String, "Stop")
        XCTAssertNil(canceled["error"])
    }

    func testAgyStopCarriesFullyIdle() {
        let swarm = AgentHook.normalized(payload(##""continuationActive":false,"fullyIdle":false,"hookEventName":"Stop","terminationReason":"NO_TOOL_CALL""##))!
        XCTAssertEqual(swarm["hook_event_name"] as? String, "Stop")
        XCTAssertEqual(swarm["fully_idle"] as? Bool, false)   // sub-agents still run: the finish waits
        let done = AgentHook.normalized(payload(##""fullyIdle":true,"hookEventName":"Stop","terminationReason":"NO_TOOL_CALL""##))!
        XCTAssertEqual(done["fully_idle"] as? Bool, true)
        let omitted = AgentHook.normalized(payload(##""hookEventName":"Stop","terminationReason":"USER_CANCELED""##))!
        XCTAssertNil(omitted["fully_idle"])
        XCTAssertNil(AgentHook.normalized(["hook_event_name": "Stop"])!["fully_idle"])   // Claude's Stop: untouched
    }

    func testClaudePayloadPassesThrough() {
        let j: [String: Any] = ["hook_event_name": "Stop", "session_id": "abc", "transcript_path": "/t.jsonl", "last_assistant_message": "done"]
        let h = AgentHook.normalized(j)!
        XCTAssertEqual(h as NSDictionary, j as NSDictionary)
        let codex: [String: Any] = ["hook_event_name": "PreToolUse", "tool_name": "shell"]
        XCTAssertEqual(AgentHook.normalized(codex)! as NSDictionary, codex as NSDictionary)
    }

    // ─── hooks.json ───

    private let cmd = "[ -n \"$KNIFE_TAB\" ] && { printf '%s ' \"$KNIFE_TAB\"; cat; } | nc -U -w 1 \"${KNIFE_SOCK:-$HOME/.knife-terminal.sock}\" >/dev/null 2>&1; exit 0"

    private func json(_ obj: Any) -> Data { try! JSONSerialization.data(withJSONObject: obj) }

    func testAgyMergedIntoMissingFile() {
        let cfg = AgentHook.agyMerged(nil, command: cmd)!
        let ours = cfg["knife-terminal"] as! [String: Any]
        XCTAssertEqual(Set(ours.keys), Set(AgentHook.agyEvents))
        let flat = ours["Stop"] as! [[String: Any]]
        XCTAssertEqual(flat.count, 1)
        XCTAssertEqual(flat[0]["command"] as? String, cmd)
        XCTAssertEqual(flat[0]["type"] as? String, "command")
        let grouped = ours["PreToolUse"] as! [[String: Any]]
        XCTAssertEqual(grouped[0]["matcher"] as? String, "")
        XCTAssertEqual((grouped[0]["hooks"] as! [[String: Any]])[0]["command"] as? String, cmd)
        XCTAssertTrue(AgentHook.agyInstalled(json(cfg)))
        XCTAssertNotNil(AgentHook.agyMerged(Data("  \n".utf8), command: cmd)) // an empty file is a fresh start
    }

    func testAgyMergeKeepsOtherHooksAndIsIdempotent() {
        let existing: [String: Any] = [
            "lint-checker": ["PostToolUse": [["matcher": "run_command", "hooks": [["type": "command", "command": "./lint.sh"]]]]],
            "reminder": ["enabled": false, "PreInvocation": [["type": "command", "command": "./reminder.sh"]]],
        ]
        XCTAssertFalse(AgentHook.agyInstalled(json(existing)))
        let once = AgentHook.agyMerged(json(existing), command: cmd)!
        XCTAssertEqual(once["lint-checker"] as? NSDictionary, existing["lint-checker"] as? NSDictionary)
        XCTAssertEqual(once["reminder"] as? NSDictionary, existing["reminder"] as? NSDictionary)
        let twice = AgentHook.agyMerged(json(once), command: cmd)!
        XCTAssertEqual(twice as NSDictionary, once as NSDictionary)
    }

    func testAgyMergeOnlyAddsMissingEvents() {
        // an older entry with just Stop (or the user's own copy under another name) gets the rest
        let existing: [String: Any] = ["mine": ["Stop": [["type": "command", "command": cmd]]]]
        let cfg = AgentHook.agyMerged(json(existing), command: cmd)!
        let ours = cfg["knife-terminal"] as! [String: Any]
        XCTAssertNil(ours["Stop"])
        XCTAssertEqual(Set(ours.keys), ["PreInvocation", "PreToolUse", "PostToolUse"])
        XCTAssertTrue(AgentHook.agyInstalled(json(cfg)))
    }

    func testAgyMergeRefusesWhatItCannotRead() {
        XCTAssertNil(AgentHook.agyMerged(Data("{ not json".utf8), command: cmd))
        XCTAssertNil(AgentHook.agyMerged(Data("[1, 2]".utf8), command: cmd))
        XCTAssertNil(AgentHook.agyMerged(json(["knife-terminal": "x"]), command: cmd))
        XCTAssertNil(AgentHook.agyMerged(json(["knife-terminal": ["Stop": "x"]]), command: cmd))
        XCTAssertFalse(AgentHook.agyInstalled(Data("{ not json".utf8)))
        XCTAssertFalse(AgentHook.agyInstalled(nil))
    }
}
