import XCTest
@testable import KnifeKit

final class MultiAgentStateTests: XCTestCase {
    func testDebateLifecycleAndSkip() {
        let lines = [
            #"{"type":"session","ts":1000,"agents":["agy","codex","claude"],"mode":"auto","lead":"agy","dir":"/tmp/d","models":{"agy":"Gemini 4 Neon (XHigh)","codex":"gpt-6.3-astra","claude":"opus-5-5"}}"#,
            #"{"type":"user","ts":1001,"turn":1,"text":"Merge the two repos"}"#,
            #"{"type":"route","ts":1002,"turn":1,"how":"debate","why":"design decision","team":["agy","codex","claude"]}"#,
            #"{"type":"phase","ts":1003,"turn":1,"phase_id":"1-r1","kind":"round","label":"Round 1/4 · Independent proposals","agents":["agy","codex","claude"],"round":1,"total":4}"#,
            #"{"type":"agent_model","ts":1004,"turn":1,"phase_id":"1-r1","agent":"claude","model":"fable-5-2"}"#,
            #"{"type":"agent_tool","ts":1005,"turn":1,"phase_id":"1-r1","agent":"claude","tool":"Read","detail":"README.md"}"#,
            #"{"type":"agent_preview","ts":1006,"turn":1,"phase_id":"1-r1","agent":"claude","text":"Draft proposal..."}"#,
            #"{"type":"agent_done","ts":1074,"turn":1,"phase_id":"1-r1","agent":"claude","model":"fable-5-2","status":"ok","elapsed":74,"verdict":"","text":"Keep industrial-design-app."}"#,
            #"{"type":"agent_done","ts":1170,"turn":1,"phase_id":"1-r1","agent":"codex","status":"ok","elapsed":170,"verdict":"","text":"Keep anything-factory."}"#,
            #"{"type":"agent_done","ts":1188,"turn":1,"phase_id":"1-r1","agent":"agy","status":"skipped","elapsed":188,"error":"skipped by user"}"#,
            #"{"type":"consensus","ts":1200,"turn":1,"title":"Merged Plan","badge":"best of both","text":"Final unified plan.","artifact":"/tmp/d/1/final.txt"}"#,
            #"{"type":"awaiting_action","ts":1201,"turn":1,"lead":"codex","agents":["codex","claude"],"can_review":true}"#,
        ]
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        let s = MultiAgentLogReader.parse(data)

        XCTAssertEqual(s.agents, ["agy", "codex", "claude"])
        XCTAssertEqual(s.models["claude"], "fable-5-2")
        XCTAssertEqual(s.models["codex"], "gpt-6.3-astra")
        XCTAssertEqual(s.models["agy"], "Gemini 4 Neon (XHigh)")
        XCTAssertEqual(s.lead, "agy")
        XCTAssertEqual(s.turns.count, 1)
        let t = s.turns[0]
        XCTAssertEqual(t.route?.how, "debate")
        XCTAssertEqual(t.phases.count, 1)
        XCTAssertTrue(t.phases[0].isComplete)
        XCTAssertEqual(t.phases[0].runs.count, 3)

        let agy = t.phases[0].runs.first { $0.agent == "agy" }
        XCTAssertEqual(agy?.status, .skipped)
        XCTAssertEqual(agy?.model, "Gemini 4 Neon (XHigh)")
        XCTAssertEqual(agy?.error, "skipped by user")

        let claude = t.phases[0].runs.first { $0.agent == "claude" }
        XCTAssertEqual(claude?.status, .ok)
        XCTAssertEqual(claude?.model, "fable-5-2")
        XCTAssertEqual(claude?.tools.count, 1)
        XCTAssertEqual(claude?.tools[0].tool, "Read")
        XCTAssertEqual(claude?.displayText, "Keep industrial-design-app.")

        XCTAssertEqual(t.consensus?.badge, "best of both")
        XCTAssertEqual(t.awaitingAction?.lead, "codex")
        XCTAssertEqual(t.awaitingAction?.canReview, true)
        XCTAssertFalse(s.isBusy)
        XCTAssertNotNil(s.pendingActionTurn)
    }

    func testIncrementalFeedHandlesSplitLinesAndActions() {
        var reader = MultiAgentLogReader()
        let full = """
        {"type":"session","ts":1,"agents":["claude","codex"],"mode":"pair","lead":"claude","dir":"/tmp/p"}
        {"type":"user","ts":2,"turn":1,"text":"Fix login bug"}
        {"type":"phase","ts":3,"turn":1,"phase_id":"1-build","kind":"build","label":"Build · claude","agents":["claude"]}
        {"type":"diff","ts":10,"turn":1,"stat":" auth.ts | 4 ++--","patch_path":"/tmp/p/1/diff.patch"}
        {"type":"agent_done","ts":12,"turn":1,"phase_id":"1-build","agent":"claude","status":"ok","elapsed":9,"text":"Fixed."}
        {"type":"turn_done","ts":15,"turn":1,"status":"ok"}

        """
        let bytes = Data(full.utf8)
        // Feed in awkward 17-byte slices to verify partial UTF-8/NDJSON buffering
        var i = 0
        while i < bytes.count {
            let end = min(bytes.count, i + 17)
            reader.feed(bytes[i..<end])
            i = end
        }
        XCTAssertEqual(reader.session.turns.count, 1)
        XCTAssertTrue(reader.session.turns[0].finished)
        XCTAssertFalse(reader.session.isBusy)
        XCTAssertEqual(reader.session.turns[0].diffs.count, 1)
        XCTAssertEqual(reader.session.turns[0].diffs[0].patchPath, "/tmp/p/1/diff.patch")
    }

    func testRelaunchSettlesOrphanedRunningTurn() {
        var reader = MultiAgentLogReader()
        let beforeCrash = """
        {"type":"session","ts":1,"agents":["claude","codex"],"mode":"debate","lead":"claude","dir":"/tmp/c"}
        {"type":"user","ts":2,"turn":1,"text":"Old prompt"}
        {"type":"phase","ts":3,"turn":1,"phase_id":"1-r1","kind":"round","label":"Round 1","agents":["claude","codex"]}

        """
        reader.feed(Data(beforeCrash.utf8))
        XCTAssertTrue(reader.session.isBusy)

        // New process starts up in the same debate dir
        let afterRestart = """
        {"type":"session","ts":50,"agents":["claude","codex"],"mode":"debate","lead":"claude","dir":"/tmp/c"}

        """
        reader.feed(Data(afterRestart.utf8))
        XCTAssertFalse(reader.session.isBusy)
        XCTAssertTrue(reader.session.turns[0].finished)
        XCTAssertEqual(reader.session.turns[0].phases[0].runs[0].status, .cancelled)
    }

    func testFilePollingDetectsAppendsAndTruncation() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ma-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try (#"{"type":"session","ts":1,"agents":["claude","codex"],"mode":"auto","lead":"claude","dir":"/tmp"}"# + "\n")
            .write(to: tmp, atomically: true, encoding: .utf8)

        var reader = MultiAgentLogReader()
        XCTAssertTrue(reader.poll(fileAt: tmp.path))
        XCTAssertFalse(reader.poll(fileAt: tmp.path)) // no new bytes
        XCTAssertEqual(reader.session.agents, ["claude", "codex"])

        let fh = try FileHandle(forWritingTo: tmp)
        try fh.seekToEnd()
        fh.write(Data((#"{"type":"user","ts":2,"turn":1,"text":"Hello"}"# + "\n").utf8))
        try fh.close()

        XCTAssertTrue(reader.poll(fileAt: tmp.path))
        XCTAssertEqual(reader.session.turns.count, 1)
        XCTAssertEqual(reader.session.turns[0].prompt, "Hello")
    }
}
