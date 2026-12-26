import Foundation

/// What a new tab starts: set in Settings. Saved as its raw value.
public enum NewTabStart: String, CaseIterable, Sendable {
    case ask, claude, agy, codex, shell

    /// The saved choice. Before there was one, the footer had a claude on/off switch: on asked at
    /// every click, off opened a plain shell, so that is what an unset choice still does.
    public static func saved(_ raw: String?, autoClaude: Bool) -> NewTabStart {
        raw.flatMap(NewTabStart.init) ?? (autoClaude ? .ask : .shell)
    }

    /// The agent it starts without asking; nil for `ask` and `shell`.
    public var agent: String? { self == .ask || self == .shell ? nil : rawValue }

    /// The arguments that start `agent` on a model and effort; empty for what isn't set, which leaves
    /// the CLI's own default. "auto" is Claude Code's word for no effort of its own: not a flag value.
    public static func arguments(agent: String, model: String?, effort: String?) -> [String] {
        var out: [String] = []
        if let model, !model.isEmpty { out += ["--model", model] }
        if let effort, !effort.isEmpty, effort != "auto" {
            out += agent == "codex" ? ["-c", "model_reasoning_effort=" + effort] : ["--effort", effort]
        }
        return out
    }
}
