import Foundation
import SwiftUI
import KnifeKit

/// One configured personal Claude Code account (from `~/.knife/claude-accounts.json` / `clauto.py`).
/// No tokens ever leave the account's own config directory; Knife only reads live `/usage` and
/// launches the official `claude` CLI (directly or through `clauto`).
struct ClaudeAccountInfo: Identifiable, Equatable, Decodable {
    let id: String
    let label: String
    let configDir: String?
    let filesDir: String
    let email: String
    let plan: String
    let configuredModel: String
    let signedIn: Bool
    let extraUsage: Bool
    let sessionPct: Int?
    let sessionReset: String
    let weekPct: Int?
    let weekReset: String
    let eligible: Bool
    let reason: String
    let error: String
    var weekResetTs: Double? = nil
    var modelBuckets: [String: ModelBucket]? = nil   // models with a weekly limit of their own (fable)

    struct ModelBucket: Equatable, Decodable {
        let pct: Int?
        let resetTs: Double?
        enum CodingKeys: String, CodingKey { case pct; case resetTs = "reset_ts" }
    }

    enum CodingKeys: String, CodingKey {
        case id, label, email, plan, eligible, reason, error
        case weekResetTs = "week_reset_ts"
        case modelBuckets = "model_buckets"
        case configDir = "config_dir"
        case filesDir = "files_dir"
        case configuredModel = "configured_model"
        case signedIn = "signed_in"
        case extraUsage = "extra_usage"
        case sessionPct = "session_pct"
        case sessionReset = "session_reset"
        case weekPct = "week_pct"
        case weekReset = "week_reset"
    }

    var shortEmail: String {
        guard !email.isEmpty else { return id }
        return email.split(separator: "@").first.map(String.init) ?? email
    }

    var displayName: String {
        email.isEmpty ? label : "\(label) (\(shortEmail))"
    }

    var usageSummary: String {
        guard signedIn else { return reason.isEmpty ? "signed out" : reason }
        let wk = weekPct.map { "\($0)% wk" } ?? "wk ?"
        let s5 = sessionPct.map { "\($0)% 5h" } ?? "5h ?"
        return "\(wk) · \(s5)"
    }
}

private struct ClautoStatusPayload: Decodable {
    let recommended: String?
    let soonestReset: String?
    let accounts: [ClaudeAccountInfo]

    enum CodingKeys: String, CodingKey {
        case recommended, accounts
        case soonestReset = "soonest_reset"
    }
}

/// Manages multiple personal Claude Code accounts inside one Knife Terminal instance (`~/.claude`,
/// `~/.claude-worker`, or any extra folders listed in `~/.knife/claude-accounts.json`).
@MainActor
final class ClaudeAccounts: ObservableObject {
    static let shared = ClaudeAccounts()

    /// Routing preference for new Claude tabs: `"auto"` (clauto soonest-reset router + 95% handoff),
    /// or a specific account id (`"main"`, `"worker"`).
    @AppStorage("claudeAccountMode") var mode: String = "auto"

    @Published private(set) var accounts: [ClaudeAccountInfo] = []
    @Published private(set) var recommendedId: String? = nil
    @Published private(set) var soonestReset: String = ""
    @Published private(set) var refreshing = false

    private var timer: Timer?

    private init() {
        guard !Instance.isSecondary else { return }
        // Seed synchronously from disk so UI knows immediately whether 2+ accounts exist
        let disk = Self.allDirs()
        accounts = disk.enumerated().map { idx, d in
            ClaudeAccountInfo(
                id: d.id, label: "Account \(idx + 1)", configDir: d.configDir,
                filesDir: d.filesDir, email: "", plan: "", configuredModel: "",
                signedIn: true, extraUsage: false, sessionPct: nil, sessionReset: "",
                weekPct: nil, weekReset: "", eligible: true, reason: "", error: ""
            )
        }
        if disk.count > 1 {
            refresh(force: false)
            timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh(force: false) }
            }
        }
    }

    var hasMultiple: Bool { !Instance.isSecondary && accounts.count > 1 }

    /// Bundled `clauto.py` path (or `~/.local/bin/clauto`).
    nonisolated static var bundledScript: String? {
        Bundle.main.path(forResource: "clauto", ofType: "py")
    }

    nonisolated static var cliCommand: String {
        let shim = NSHomeDirectory() + "/.local/bin/clauto"
        if FileManager.default.isExecutableFile(atPath: shim) { return "clauto" }
        if let bundled = bundledScript { return "python3 -I \(shellQuote(bundled))" }
        return "claude"
    }

    struct AccountDirs: Sendable {
        let id: String
        let configDir: String?   // nil => unset CLAUDE_CONFIG_DIR
        let filesDir: String     // ~/.claude or ~/.claude-worker
        let claudeJSON: String   // ~/.claude.json or ~/.claude-worker/.claude.json
    }

    /// Thread-safe discovery of all configured Claude Code account directories on this Mac.
    /// In a secondary Knife instance (Knife 2), stays strictly scoped to `Instance`.
    nonisolated static func allDirs() -> [AccountDirs] {
        if Instance.isSecondary {
            return [AccountDirs(id: "instance", configDir: Instance.claudeConfigDir,
                                filesDir: Instance.claudeDir, claudeJSON: Instance.claudeJSON)]
        }
        let home = NSHomeDirectory()
        let cfgPath = home + "/.knife/claude-accounts.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = root["accounts"] as? [[String: Any]], !list.isEmpty {
            let parsed: [AccountDirs] = list.compactMap { item in
                guard let id = item["id"] as? String, !id.isEmpty else { return nil }
                let rawCfg = (item["config_dir"] as? String)?.trimmingCharacters(in: .whitespaces)
                let cfg = (rawCfg?.isEmpty == false) ? (rawCfg! as NSString).expandingTildeInPath : nil
                let filesDir = cfg ?? (home + "/.claude")
                let cjson = cfg.map { $0 + "/.claude.json" } ?? (home + "/.claude.json")
                return AccountDirs(id: id, configDir: cfg, filesDir: filesDir, claudeJSON: cjson)
            }
            if !parsed.isEmpty { return parsed }
        }
        var out: [AccountDirs] = []
        let fm = FileManager.default
        if fm.fileExists(atPath: home + "/.claude") {
            out.append(AccountDirs(id: "main", configDir: nil, filesDir: home + "/.claude", claudeJSON: home + "/.claude.json"))
        }
        if fm.fileExists(atPath: home + "/.claude-worker") {
            out.append(AccountDirs(id: "worker", configDir: home + "/.claude-worker",
                                   filesDir: home + "/.claude-worker", claudeJSON: home + "/.claude-worker/.claude.json"))
        }
        if out.isEmpty {
            out.append(AccountDirs(id: "main", configDir: nil, filesDir: home + "/.claude", claudeJSON: home + "/.claude.json"))
        }
        return out
    }

    /// Detect which account a transcript file path belongs to (e.g. `~/.claude-worker/...` → `worker`).
    nonisolated static func account(forPath path: String?) -> AccountDirs? {
        guard let path, !path.isEmpty else { return nil }
        let dirs = allDirs()
        // Check non-default config_dirs first (more specific prefix)
        for d in dirs where d.configDir != nil {
            if path.hasPrefix(d.filesDir + "/") || path == d.filesDir { return d }
        }
        for d in dirs where d.configDir == nil {
            if path.hasPrefix(d.filesDir + "/") || path == d.filesDir { return d }
        }
        return nil
    }

    /// Shell command to launch a new Claude tab according to the current routing mode (or explicit override),
    /// on `model`, else the default model for new tabs.
    func launchCommand(account overrideId: String? = nil, model: AgentModelFamily? = nil) -> String {
        let flags = NewTabs.flags(.claude, model: model)
        guard hasMultiple else { return "claude" + flags }
        let choice = overrideId ?? mode
        if choice == "auto" { return Self.cliCommand + flags }
        return "\(Self.cliCommand) --account \(choice)" + flags   // clauto reads its own flags first
    }

    /// Shell command to restore a new or continued Claude tab.
    func restoreCommand(account overrideId: String? = nil) -> String {
        guard hasMultiple else { return "claude -c" }
        let choice = overrideId ?? mode
        if choice == "auto" { return Self.cliCommand }
        return "\(Self.cliCommand) --account \(choice) -c"
    }

    /// Shell command to resume a specific Claude session ID on the exact account folder that owns it.
    nonisolated static func resumeCommand(sessionId: String, filesDir: String?) -> String {
        if let filesDir, let acct = account(forPath: filesDir) {
            if let cd = acct.configDir {
                return "CLAUDE_CONFIG_DIR=\(shellQuote(cd)) claude --resume \(sessionId)"
            }
            if !Instance.isSecondary {
                return "env -u CLAUDE_CONFIG_DIR claude --resume \(sessionId)"
            }
        }
        return "claude --resume \(sessionId)"
    }

    /// Short footer button label (e.g. `claude: auto ▾` or `claude: acct 2 · 7% ▾`).
    var footerLabel: String {
        if mode == "auto" {
            if let rec = recommendedId, let a = accounts.first(where: { $0.id == rec }), let wk = a.weekPct {
                return "claude: auto (\(a.id == "main" ? "1" : a.id == "worker" ? "2" : a.id) · \(wk)%)"
            }
            return "claude: auto"
        }
        if let a = accounts.first(where: { $0.id == mode }) {
            let short = a.id == "main" ? "acct 1" : a.id == "worker" ? "acct 2" : a.id
            if let wk = a.weekPct { return "claude: \(short) · \(wk)%" }
            return "claude: \(short)"
        }
        return "claude: \(mode)"
    }

    /// Refresh live usage of all personal accounts off-main via `clauto.py status --json`.
    func refresh(force: Bool = false) {
        guard !Instance.isSecondary, !refreshing else { return }
        guard let script = Self.bundledScript else { return }
        refreshing = true
        var baseEnv = TabModel.shellEnvironment()
        baseEnv["PATH"] = Manifest.userPATH
        let env = baseEnv
        Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            var args = ["-I", script, "status", "--json"]
            if force { args.append("--refresh") }
            proc.arguments = args
            proc.environment = env
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            proc.standardInput = FileHandle.nullDevice
            var decoded: ClautoStatusPayload? = nil
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    decoded = try? JSONDecoder().decode(ClautoStatusPayload.self, from: data)
                }
            } catch {}
            let result = decoded
            await MainActor.run {
                let store = ClaudeAccounts.shared
                store.refreshing = false
                if let result, !result.accounts.isEmpty {
                    store.accounts = result.accounts
                    store.recommendedId = result.recommended
                    store.soonestReset = result.soonestReset ?? ""
                }
            }
        }
    }
}
