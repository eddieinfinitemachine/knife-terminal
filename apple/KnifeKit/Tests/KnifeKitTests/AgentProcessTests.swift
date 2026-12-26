import XCTest
@testable import KnifeKit

final class AgentProcessTests: XCTestCase {
    private func agent(_ path: String, _ comm: String = "") -> String? { AgentProcess.agent(path: path, startedAs: comm) }

    func testClaudeHoweverItWasInstalled() {
        XCTAssertEqual(agent("/Users/x/.local/share/claude/versions/2.1.270", "2.1.270"), "claude")
        XCTAssertEqual(agent("/Users/x/.local/bin/claude", "claude"), "claude")
        // npm: missed until 2026-12-26, so these tabs were saved without their conversation
        XCTAssertEqual(agent("/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe", "claude.exe"), "claude")
    }

    func testCodexAndAgy() {
        XCTAssertEqual(agent("/opt/homebrew/bin/codex"), "codex")
        XCTAssertEqual(agent("/Users/x/.local/bin/agy"), "agy")
        XCTAssertEqual(agent("", "agy"), "agy")
    }

    func testOtherProcessesAreNoAgent() {
        XCTAssertNil(agent("/bin/zsh", "zsh"))
        XCTAssertNil(agent("/Applications/Claude.app/Contents/MacOS/Claude", "Claude"))
        XCTAssertNil(agent("/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/vendor/ripgrep/rg", "rg"))
    }
}
