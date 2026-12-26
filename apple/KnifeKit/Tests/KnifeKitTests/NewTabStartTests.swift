import XCTest
@testable import KnifeKit

final class NewTabStartTests: XCTestCase {
    func testUnsetKeepsWhatTheOldSwitchDid() {
        XCTAssertEqual(NewTabStart.saved(nil, autoClaude: true), .ask)
        XCTAssertEqual(NewTabStart.saved(nil, autoClaude: false), .shell)
        XCTAssertEqual(NewTabStart.saved("bogus", autoClaude: false), .shell)
        XCTAssertEqual(NewTabStart.saved("claude", autoClaude: false), .claude)
    }

    func testOnlyAnAgentStartsWithoutAsking() {
        XCTAssertNil(NewTabStart.ask.agent)
        XCTAssertNil(NewTabStart.shell.agent)
        XCTAssertEqual(NewTabStart.codex.agent, "codex")
    }

    func testArguments() {
        XCTAssertEqual(NewTabStart.arguments(agent: "claude", model: "opus", effort: "high"), ["--model", "opus", "--effort", "high"])
        XCTAssertEqual(NewTabStart.arguments(agent: "claude", model: "opus", effort: "auto"), ["--model", "opus"])
        XCTAssertEqual(NewTabStart.arguments(agent: "codex", model: "gpt-6-astra", effort: "low"),
                       ["--model", "gpt-6-astra", "-c", "model_reasoning_effort=low"])
        XCTAssertEqual(NewTabStart.arguments(agent: "agy", model: nil, effort: nil), [])
    }
}
