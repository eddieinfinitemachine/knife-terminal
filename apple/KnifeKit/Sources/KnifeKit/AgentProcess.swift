import Foundation

/// Which agent a running process is, from its executable path and the name it was started under.
///
/// By path, not process name: Claude Code renames itself to its version, so the kernel reports "2.1.270" and
/// only the path (~/.local/share/claude/versions/2.1.270) still says what it is. Installed through npm or
/// Homebrew's npm, the binary is …/@anthropic-ai/claude-code/bin/claude.exe, on a Mac too. agy keeps its name
/// (~/.local/bin/agy, checked against 1.5.15), and has no path at all once it has updated itself while running.
public enum AgentProcess {
    public static func agent(path: String, startedAs comm: String) -> String? {
        let name = (path as NSString).lastPathComponent
        if name == "claude" || name == "claude.exe" || path.contains("/claude/") { return "claude" }
        if name == "codex" || path.contains("/codex/") { return "codex" }
        if name == "agy" || comm == "agy" { return "agy" }
        return nil
    }
}
