import Foundation

// What the usage panel shows, read from what each AI's own CLI reports: Claude Code's status line
// payload, `codex app-server`'s account/rateLimits/read, and `agy usage --json`. No model is called.

/// One plan limit: how much of it is used, and when it starts over.
public struct LimitWindow: Equatable, Sendable, Identifiable {
    public var label: String      // "5h", "week", "Gemini 5h"
    public var used: Double       // percent, 0–100
    public var resets: Date?
    public var id: String { label }

    public init(_ label: String, used: Double, resets: Date?) {
        self.label = label; self.used = min(100, max(0, used)); self.resets = resets
    }

    /// Two readings of the same limit. Use only goes up until a reset, so within one window the higher
    /// is the newer; across a reset, the later window is. A reading whose window has passed says nothing.
    public static func newest(_ a: LimitWindow?, _ b: LimitWindow?, now: Date = Date()) -> LimitWindow? {
        func live(_ w: LimitWindow?) -> LimitWindow? { w.flatMap { ($0.resets ?? .distantFuture) > now ? $0 : nil } }
        guard let x = live(a) else { return live(b) }
        guard let y = live(b) else { return x }
        if let i = x.resets, let j = y.resets, abs(i.timeIntervalSince(j)) > 3600 { return i > j ? x : y }
        var top = x.used >= y.used ? x : y
        top.resets = top.resets ?? x.resets ?? y.resets
        return top
    }

    /// The reply to `account/rateLimits/read` (one JSON-RPC line). nil: not that reply, or an error.
    public static func codex(_ line: Data) -> (plan: String, windows: [LimitWindow])? {
        guard let root = object(line), let result = root["result"] as? [String: Any],
              let limits = result["rateLimits"] as? [String: Any] else { return nil }
        let windows = ["primary", "secondary"].compactMap { key -> LimitWindow? in
            guard let w = limits[key] as? [String: Any], let used = number(w["usedPercent"]) else { return nil }
            return LimitWindow(name(minutes: number(w["windowDurationMins"])), used: used, resets: date(w["resetsAt"]))
        }
        return (limits["planType"] as? String ?? "", windows.sorted { rank($0) < rank($1) })
    }

    /// The reply to `account/usage/read`: the tokens of the day it calls today, if it has that day yet.
    public static func codexToday(_ line: Data, now: Date = Date(), calendar: Calendar = .current) -> Int? {
        guard let days = (object(line)?["result"] as? [String: Any])?["dailyUsageBuckets"] as? [[String: Any]] else { return nil }
        let c = calendar.dateComponents([.year, .month, .day], from: now)
        let key = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        return days.last { $0["startDate"] as? String == key }.flatMap { number($0["tokens"]).map(Int.init) }
    }

    /// `agy usage --json`: Gemini and the Claude/GPT models agy runs are metered apart, each by 5 hours and by week.
    public static func agy(_ data: Data) -> [LimitWindow]? {
        guard let root = object(data), let command = root["command"] as? [String: Any],
              let groups = (command["data"] as? [String: Any])?["groups"] as? [[String: Any]] else { return nil }
        let iso = ISO8601DateFormatter()
        return groups.flatMap { group -> [LimitWindow] in
            let family = (group["name"] as? String ?? "").hasPrefix("Gemini") ? "Gemini" : "Claude/GPT"
            return (group["buckets"] as? [[String: Any]] ?? []).compactMap { b -> LimitWindow? in
                guard let left = number(b["remaining_fraction"]) else { return nil }
                let window = b["window"] as? String == "5h" ? "5h" : "week"
                return LimitWindow("\(family) \(window)", used: (1 - left) * 100, resets: (b["reset_time"] as? String).flatMap(iso.date(from:)))
            }.sorted { rank($0) < rank($1) }
        }
    }

    private static func rank(_ w: LimitWindow) -> Int { w.label.hasSuffix("5h") ? 0 : 1 }

    private static func name(minutes: Double?) -> String {
        switch minutes {
        case 300?: return "5h"
        case 10080?: return "week"
        case let m? where m >= 1440: return "\(Int(m / 1440))d"
        case let m?: return "\(Int((m / 60).rounded()))h"
        case nil: return "limit"
        }
    }
}

/// A Claude chat as Claude Code last reported it to its status line.
public struct ChatUsage: Equatable, Sendable {
    public var sessionId = ""
    public var transcript = ""       // whose folder says which account it runs on
    public var model = ""
    public var effort: String?
    public var tokens = 0            // in the context window now
    public var windowSize = 0
    public var cost: Double?         // dollars at API prices, Claude Code's own estimate
    public var seconds: Double = 0   // since the session began
    public var workingSeconds: Double = 0
    public var added = 0, removed = 0
    public var fiveHour: LimitWindow?, weekly: LimitWindow?

    public var contextPercent: Double? { windowSize > 0 ? min(100, Double(tokens) / Double(windowSize) * 100) : nil }

    public init?(statusLine data: Data) {
        guard let j = object(data), let sid = j["session_id"] as? String, !sid.isEmpty else { return nil }
        sessionId = sid
        transcript = j["transcript_path"] as? String ?? ""
        let m = j["model"] as? [String: Any]
        model = m?["display_name"] as? String ?? m?["id"] as? String ?? ""
        effort = (j["effort"] as? [String: Any])?["level"] as? String
        let c = j["context_window"] as? [String: Any]
        tokens = Int(number(c?["total_input_tokens"]) ?? 0)
        windowSize = Int(number(c?["context_window_size"]) ?? 0)
        let k = j["cost"] as? [String: Any]
        cost = number(k?["total_cost_usd"])
        seconds = (number(k?["total_duration_ms"]) ?? 0) / 1000
        workingSeconds = (number(k?["total_api_duration_ms"]) ?? 0) / 1000
        added = Int(number(k?["total_lines_added"]) ?? 0)
        removed = Int(number(k?["total_lines_removed"]) ?? 0)
        let r = j["rate_limits"] as? [String: Any]
        func window(_ key: String, _ label: String) -> LimitWindow? {
            guard let w = r?[key] as? [String: Any], let used = number(w["used_percentage"]) else { return nil }
            return LimitWindow(label, used: used, resets: date(w["resets_at"]))
        }
        fiveHour = window("five_hour", "5h")
        weekly = window("seven_day", "week")
    }
}

private func object(_ d: Data) -> [String: Any]? { try? JSONSerialization.jsonObject(with: d) as? [String: Any] }
private func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
private func date(_ v: Any?) -> Date? { number(v).map { Date(timeIntervalSince1970: $0) } }
