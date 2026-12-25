import Foundation

// ─── Agent hook payloads, in the one shape the app's socket handler reads ───
// Claude Code and Codex send `hook_event_name` (snake_case) with Claude's event names. The
// Antigravity CLI (`agy`, checked against 1.5.15) sends camelCase protojson (`hookEventName`,
// `toolCall.name`, `terminationReason`) with events of its own, and its hooks.json is a map of
// named hooks, not Claude's `{"hooks": {event: […]}}`. Its hooks run as children of the agy
// process, so they see the tab's KNIFE_TAB / KNIFE_SOCK like Claude's do.

public enum AgentHook {
    /// What marks a hook command as Knife's: every version pipes to a socket with this in its path.
    public static let marker = "knife-terminal.sock"

    /// The agy events Knife hooks. agy 1.5.15 loads SessionStart, PreInvocation, PostInvocation,
    /// PreToolUse, PostToolUse and Stop (it ignores UserPromptSubmit). None of them says "waiting on a
    /// permission prompt", and none fires when agy exits.
    public static let agyEvents = ["PreInvocation", "PreToolUse", "PostToolUse", "Stop"]
    /// The name Knife's entry goes under in agy's hooks.json.
    public static let agyHookName = "knife-terminal"

    /// `payload` as the socket handler reads it. Claude and Codex payloads pass through unchanged. An agy
    /// payload is mapped onto Claude's names: PreInvocation (every model call; the first one of a turn is
    /// the nearest thing agy has to a prompt submit) → UserPromptSubmit; PreToolUse / PostToolUse keep
    /// theirs, with `tool_name`; Stop stays Stop, or StopFailure when the loop ended on an error. A Stop keeps
    /// agy's `fullyIdle` as `fully_idle` (absent when agy leaves it out): false means sub-agents still run.
    /// agy's transcriptPath and conversationId are left out on purpose: the chat view reads only
    /// Claude's and Codex's transcript formats, and a session id would be resumed with `claude --resume`.
    /// nil: an agy event Knife has no use for.
    public static func normalized(_ payload: [String: Any]) -> [String: Any]? {
        guard payload["hook_event_name"] == nil, let event = payload["hookEventName"] as? String else { return payload }
        var out: [String: Any] = [:]
        if let cwd = payload["cwd"] as? String { out["cwd"] = cwd }
        switch event {
        case "PreInvocation":
            out["hook_event_name"] = "UserPromptSubmit"
        case "PreToolUse", "PostToolUse":
            out["hook_event_name"] = event
            if let name = (payload["toolCall"] as? [String: Any])?["name"] as? String { out["tool_name"] = name }
        case "Stop":
            if payload["terminationReason"] as? String == "ERROR" {
                out["hook_event_name"] = "StopFailure"
                if let err = payload["error"] as? String, !err.isEmpty { out["error"] = err }
            } else {
                out["hook_event_name"] = "Stop"
                if let idle = payload["fullyIdle"] as? Bool { out["fully_idle"] = idle }
            }
        default:
            return nil
        }
        return out
    }

    /// agy's hooks.json with Knife's hook (`command`) added for each of `agyEvents` that no named hook
    /// in it already sends to Knife. Everything else in the file is kept. nil when the file isn't the
    /// JSON object of named hooks we expect: writing then would replace the user's hooks with ours.
    public static func agyMerged(_ existing: Data?, command: String) -> [String: Any]? {
        var cfg: [String: Any] = [:]
        if let existing, !(String(data: existing, encoding: .utf8) ?? "x").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let j = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] else { return nil }
            cfg = j
        }
        if cfg[agyHookName] != nil, !(cfg[agyHookName] is [String: Any]) { return nil }
        var ours = cfg[agyHookName] as? [String: Any] ?? [:]
        for ev in agyEvents where !sendsToKnife(cfg, ev) {
            if ours[ev] != nil, !(ours[ev] is [Any]) { return nil }
            let handler: [String: Any] = ["type": "command", "command": command]
            // tool events take a matcher group ("" matches every tool); the others a flat list of handlers
            let entry: [String: Any] = ev.hasSuffix("ToolUse") ? ["matcher": "", "hooks": [handler]] : handler
            ours[ev] = (ours[ev] as? [Any] ?? []) + [entry]
        }
        cfg[agyHookName] = ours
        return cfg
    }

    /// Every one of `agyEvents` already reaches Knife from some named hook in this hooks.json.
    public static func agyInstalled(_ data: Data?) -> Bool {
        guard let data, let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return agyEvents.allSatisfy { sendsToKnife(cfg, $0) }
    }

    private static func sendsToKnife(_ cfg: [String: Any], _ event: String) -> Bool {
        cfg.values.contains { hook in
            guard let handlers = (hook as? [String: Any])?[event] as? [Any],
                  let d = try? JSONSerialization.data(withJSONObject: handlers),
                  let s = String(data: d, encoding: .utf8) else { return false }
            return s.contains(marker)
        }
    }
}
