import Foundation
import SwiftUI
import KnifeKit

/// Per-agent model + effort (+ optional Claude account) override for a multi-agent tab.
/// Saved atomically to `$KNIFE_DEBATE_DIR/overrides.json` so `knife-debate.sh` picks it up
/// on the very next agent invocation with zero restart, and persisted across relaunches.
struct AgentModelOverride: Codable, Equatable, Sendable {
    var model: String?       // exact CLI slug/alias (e.g. "opus", "gpt-6.3-astra", "gemini-4-neon-xhigh")
    var effort: String?      // e.g. "low", "medium", "high", "xhigh", "max", "ultra", "persistent", "auto"
    var account: String?     // optional Claude account id ("auto" | "main" | "worker")
    var label: String?       // human-readable badge label (e.g. "Gemini Neon (XHigh)", "gpt-6.3-astra · high")

    var isEmpty: Bool {
        (model ?? "").isEmpty && (effort ?? "").isEmpty && (account ?? "").isEmpty
    }
}

struct AgentModelFamily: Identifiable, Equatable {
    let id: String           // base identifier (e.g. "gemini-4-neon", "gpt-6.3-astra", "opus")
    let label: String        // display name (e.g. "Gemini Neon", "gpt-6.3-astra", "opus")
    let efforts: [String]    // supported effort levels; empty if fixed-effort model
    /// Map (effort) -> exact CLI `--model` argument (for `agy`, effort is encoded in the slug!).
    let slugByEffort: [String: String]
}

/// Discovers available models and reasoning efforts for all 4 frontier CLIs (Claude, Codex, agy, Gemini)
/// and manages per-tab `$KNIFE_DEBATE_DIR/overrides.json` reads/writes.
@MainActor
final class TeamModelCatalog: ObservableObject {
    static let shared = TeamModelCatalog()

    @Published private(set) var codexFamilies: [AgentModelFamily] = []
    @Published private(set) var agyFamilies: [AgentModelFamily] = []
    @Published private(set) var defaults: [String: String] = [:] // agent -> default configured label

    /// Per-debate-dir overrides cache so both `MultiAgentPane` and footer `AgentPicker` stay in instant sync.
    @Published private var overridesByDir: [String: [String: AgentModelOverride]] = [:]

    let claudeFamilies: [AgentModelFamily] = ChatTranscript.models.map { m in
        AgentModelFamily(id: m, label: m, efforts: ChatTranscript.efforts, slugByEffort: [:])
    }

    let geminiFamilies: [AgentModelFamily] = [
        AgentModelFamily(id: "gemini-2.5-pro", label: "gemini-2.5-pro", efforts: [], slugByEffort: [:]),
        AgentModelFamily(id: "gemini-2.5-flash", label: "gemini-2.5-flash", efforts: [], slugByEffort: [:]),
        AgentModelFamily(id: "auto", label: "auto", efforts: [], slugByEffort: [:]),
    ]

    private init() {
        codexFamilies = Self.loadCodexCache()
        agyFamilies = Self.defaultAgyFamilies
        let cdir = Instance.claudeDir
        defaults = Self.detectConfiguredDefaults(claudeDir: cdir)
        overridesByDir[NewTabs.modelsDir] = Self.readOverridesFile(dir: NewTabs.modelsDir) // the footer reads it while drawing
        // Refresh live `agy models` once in the background so newly released agy models appear automatically
        Task.detached(priority: .utility) {
            let liveAgy = Self.fetchLiveAgyFamilies()
            let freshCodex = Self.loadCodexCache()
            let freshDefaults = Self.detectConfiguredDefaults(claudeDir: cdir)
            await MainActor.run {
                if !liveAgy.isEmpty { TeamModelCatalog.shared.agyFamilies = liveAgy }
                if !freshCodex.isEmpty { TeamModelCatalog.shared.codexFamilies = freshCodex }
                TeamModelCatalog.shared.defaults = freshDefaults
            }
        }
    }

    func families(for agent: Agent) -> [AgentModelFamily] {
        switch agent {
        case .claude: return claudeFamilies
        case .codex:  return codexFamilies
        case .agy:    return agyFamilies
        case .gemini: return geminiFamilies
        }
    }

    // ─── Per-tab overrides storage (`$KNIFE_DEBATE_DIR/overrides.json`) ───

    func overrides(for dir: String?) -> [String: AgentModelOverride] {
        guard let dir, !dir.isEmpty else { return [:] }
        if let cached = overridesByDir[dir] { return cached }
        let loaded = Self.readOverridesFile(dir: dir)
        overridesByDir[dir] = loaded
        return loaded
    }

    func override(for agent: String, dir: String?) -> AgentModelOverride? {
        overrides(for: dir)[agent]
    }

    /// Display label for `agent` in a tab: explicit override label > live session model > CLI config default.
    func displayLabel(for agent: String, dir: String?, sessionModel: String? = nil) -> String? {
        if let ov = override(for: agent, dir: dir) {
            let formatted = Self.formatOverrideLabel(agent: agent, ov: ov)
            if !formatted.isEmpty { return formatted }
        }
        if let sm = sessionModel, !sm.isEmpty { return sm }
        return defaults[agent]
    }

    /// Active (model family, effort) selection for checkmarks in menus.
    func currentSelection(for agent: Agent, dir: String?, sessionModel: String? = nil) -> (familyId: String?, effort: String?) {
        let fams = families(for: agent)
        if let ov = override(for: agent.rawValue, dir: dir) {
            if let m = ov.model, !m.isEmpty {
                if agent == .agy {
                    for f in fams {
                        if f.id == m { return (f.id, ov.effort ?? f.efforts.last) }
                        if let hit = f.slugByEffort.first(where: { $0.value == m }) {
                            return (f.id, ov.effort ?? hit.key)
                        }
                    }
                }
                return (m, ov.effort)
            }
            if let e = ov.effort, !e.isEmpty {
                let parsed = Self.parseDefault(agent: agent, label: sessionModel ?? defaults[agent.rawValue], families: fams)
                return (parsed.familyId, e)
            }
        }
        return Self.parseDefault(agent: agent, label: sessionModel ?? defaults[agent.rawValue], families: fams)
    }

    func setModel(_ family: AgentModelFamily, for agent: Agent, dir: String?, sessionModel: String? = nil) {
        guard let dir, !dir.isEmpty else { return }
        var map = overrides(for: dir)
        map[agent.rawValue] = choosing(family, for: agent, dir: dir, sessionModel: sessionModel)
        save(map, to: dir)
    }

    /// `dir`'s choice for `agent` moved to `family`: it keeps the effort in use where the model has it. Saves nothing.
    func choosing(_ family: AgentModelFamily, for agent: Agent, dir: String?, sessionModel: String? = nil) -> AgentModelOverride {
        var cur = override(for: agent.rawValue, dir: dir) ?? AgentModelOverride()
        let curSel = currentSelection(for: agent, dir: dir, sessionModel: sessionModel)
        var nextEffort = cur.effort ?? curSel.effort
        if !family.efforts.isEmpty {
            if let e = nextEffort, !family.efforts.contains(e) {
                nextEffort = family.efforts.contains("high") ? "high" : family.efforts.last
            } else if nextEffort == nil {
                nextEffort = family.efforts.contains("high") ? "high" : family.efforts.last
            }
        } else {
            nextEffort = nil
        }

        if agent == .agy {
            if let e = nextEffort, let slug = family.slugByEffort[e] {
                cur.model = slug
                cur.effort = e
                cur.label = "\(family.label) (\(Self.prettyEffort(e)))"
            } else {
                cur.model = family.id
                cur.effort = nil
                cur.label = family.label
            }
        } else {
            cur.model = family.id
            cur.effort = nextEffort
            cur.label = nil // the last pick's; formatOverrideLabel would hand it back
            cur.label = Self.formatOverrideLabel(agent: agent.rawValue, ov: cur)
        }
        return cur
    }

    func setEffort(_ effort: String, for agent: Agent, dir: String?, sessionModel: String? = nil) {
        guard let dir, !dir.isEmpty else { return }
        var map = overrides(for: dir)
        var cur = map[agent.rawValue] ?? AgentModelOverride()
        let sel = currentSelection(for: agent, dir: dir, sessionModel: sessionModel)
        let fams = families(for: agent)
        let fam = fams.first { $0.id == sel.familyId }

        if agent == .agy, let fam {
            if let slug = fam.slugByEffort[effort] {
                cur.model = slug
                cur.effort = effort
                cur.label = "\(fam.label) (\(Self.prettyEffort(effort)))"
            } else {
                cur.effort = effort
                cur.label = "\(fam.label) (\(Self.prettyEffort(effort)))"
            }
        } else {
            if cur.model == nil, let fid = sel.familyId { cur.model = fid }
            cur.effort = effort
            cur.label = nil // the last pick's; formatOverrideLabel would hand it back
            cur.label = Self.formatOverrideLabel(agent: agent.rawValue, ov: cur)
        }
        map[agent.rawValue] = cur
        save(map, to: dir)
    }

    func applyExternalOverrides(_ map: [String: AgentModelOverride], for dir: String) {
        if overridesByDir[dir] != map {
            overridesByDir[dir] = map
        }
    }

    func setClaudeAccount(_ accountId: String?, dir: String?) {
        guard let dir, !dir.isEmpty else { return }
        var map = overrides(for: dir)
        var cur = map["claude"] ?? AgentModelOverride()
        cur.account = accountId
        if cur.isEmpty { map.removeValue(forKey: "claude") } else { map["claude"] = cur }
        save(map, to: dir)
    }

    func clearOverride(for agent: Agent, dir: String?) {
        guard let dir, !dir.isEmpty else { return }
        var map = overrides(for: dir)
        map.removeValue(forKey: agent.rawValue)
        save(map, to: dir)
    }

    private func save(_ map: [String: AgentModelOverride], to dir: String) {
        overridesByDir[dir] = map
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: dir + "/overrides.json")
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: url, options: .atomic)
        }
    }

    nonisolated static func readOverridesFile(dir: String) -> [String: AgentModelOverride] {
        let url = URL(fileURLWithPath: dir + "/overrides.json")
        guard let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: AgentModelOverride].self, from: data) else {
            return [:]
        }
        return map
    }

    // ─── Formatting & Parsing Helpers ───

    private static func prettyEffort(_ e: String) -> String {
        switch e.lowercased() {
        case "xhigh": return "XHigh"
        default: return e.prefix(1).uppercased() + e.dropFirst()
        }
    }

    private static func formatOverrideLabel(agent: String, ov: AgentModelOverride) -> String {
        if let lbl = ov.label, !lbl.isEmpty { return lbl }
        let m = ov.model ?? ""
        let e = ov.effort ?? ""
        if !m.isEmpty && !e.isEmpty && e != "auto" { return "\(m) · \(e)" }
        if !m.isEmpty { return m }
        if !e.isEmpty { return e }
        return ""
    }

    private static func parseDefault(agent: Agent, label: String?, families: [AgentModelFamily]) -> (familyId: String?, effort: String?) {
        guard let label, !label.isEmpty else { return (nil, nil) }
        if agent == .agy {
            // e.g. "Gemini 4 Neon (XHigh)" or "Gemini Neon (High)" or "gemini-4-neon-xhigh"
            let lc = label.lowercased()
            var effort: String? = nil
            for e in ["xhigh", "high", "medium", "low"] {
                if lc.contains("(\(e))") || lc.hasSuffix("-\(e)") { effort = e; break }
            }
            for f in families {
                let words = f.label.lowercased().split(separator: " ")
                if f.id.lowercased() == lc || f.slugByEffort.values.contains(label) || words.allSatisfy({ lc.contains($0) }) {
                    return (f.id, effort)
                }
            }
            return (nil, effort)
        }
        let parts = label.components(separatedBy: " · ")
        let rawModel = parts[0].trimmingCharacters(in: .whitespaces)
        let rawEffort = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
        if agent == .claude {
            // "opus-5-5" -> family "opus"
            for f in families where rawModel.lowercased().hasPrefix(f.id.lowercased()) {
                return (f.id, rawEffort)
            }
        }
        return (rawModel, rawEffort)
    }

    // ─── Static & Live Catalog Loaders (off-main safe) ───

    private nonisolated static let defaultAgyFamilies: [AgentModelFamily] = [
        AgentModelFamily(id: "gemini-4-neon", label: "Gemini Neon", efforts: ["low", "medium", "high", "xhigh"],
                         slugByEffort: ["low": "gemini-4-neon-low", "medium": "gemini-4-neon-medium", "high": "gemini-4-neon-high", "xhigh": "gemini-4-neon-xhigh"]),
        AgentModelFamily(id: "gemini-4-carbon", label: "Gemini Carbon", efforts: ["low", "medium", "high"],
                         slugByEffort: ["low": "gemini-4-carbon-low", "medium": "gemini-4-carbon-medium", "high": "gemini-4-carbon-high"]),
        AgentModelFamily(id: "gemini-helium", label: "Gemini Helium", efforts: ["low", "medium", "high", "xhigh"],
                         slugByEffort: ["low": "gemini-helium-low", "medium": "gemini-helium-medium", "high": "gemini-helium-high", "xhigh": "gemini-helium-xhigh"]),
        AgentModelFamily(id: "gemini-4-hydrogen", label: "Gemini Hydrogen", efforts: ["low", "medium", "high", "xhigh"],
                         slugByEffort: ["low": "gemini-4-hydrogen-low", "medium": "gemini-4-hydrogen-medium", "high": "gemini-4-hydrogen-high", "xhigh": "gemini-4-hydrogen-xhigh"]),
        AgentModelFamily(id: "gemini-pro-orchestrator-neon", label: "Orchestrator (Neon)", efforts: [], slugByEffort: [:]),
        AgentModelFamily(id: "gemini-pro-orchestrator", label: "Orchestrator (Carbon)", efforts: [], slugByEffort: [:]),
        AgentModelFamily(id: "claude-opus-5-5", label: "Claude Opus 5.5", efforts: ["low", "medium", "high"],
                         slugByEffort: ["low": "claude-opus-5-5-low", "medium": "claude-opus-5-5-medium", "high": "claude-opus-5-5-high"]),
        AgentModelFamily(id: "claude-sonnet-5-5", label: "Claude Sonnet 5.5", efforts: ["low", "medium", "high"],
                         slugByEffort: ["low": "claude-sonnet-5-5-low", "medium": "claude-sonnet-5-5-medium", "high": "claude-sonnet-5-5-high"]),
    ]

    /// Reads Codex's own `~/.codex/models_cache.json` directly (zero subprocess, <1ms).
    private nonisolated static func loadCodexCache() -> [AgentModelFamily] {
        let path = NSHomeDirectory() + "/.codex/models_cache.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let models = root["models"] as? [[String: Any]] {
            var out: [AgentModelFamily] = []
            var seen: Set<String> = []
            for m in models {
                guard let slug = (m["slug"] as? String) ?? (m["id"] as? String), !slug.isEmpty,
                      seen.insert(slug).inserted else { continue }
                let levels = (m["supported_reasoning_levels"] as? [[String: Any]] ?? [])
                    .compactMap { $0["effort"] as? String }
                out.append(AgentModelFamily(id: slug, label: slug,
                                            efforts: levels.isEmpty ? ["low", "medium", "high", "xhigh"] : levels,
                                            slugByEffort: [:]))
                if out.count >= 12 { break }
            }
            if !out.isEmpty { return out }
        }
        return [
            AgentModelFamily(id: "gpt-6.3-astra", label: "gpt-6.3-astra", efforts: ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"], slugByEffort: [:]),
            AgentModelFamily(id: "gpt-6.2-astra", label: "gpt-6.2-astra", efforts: ["low", "medium", "high", "xhigh", "max", "ultra"], slugByEffort: [:]),
            AgentModelFamily(id: "gpt-6.2-sol", label: "gpt-6.2-sol", efforts: ["low", "medium", "high", "xhigh", "max", "ultra"], slugByEffort: [:]),
        ]
    }

    /// Parses `agy models` (`slug\tDisplay Name (Effort)`) grouped into clean families.
    private nonisolated static func fetchLiveAgyFamilies() -> [AgentModelFamily] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["agy", "models"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Manifest.userPATH
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return [] }
            let effortOrder = ["low", "medium", "high", "xhigh"]
            var order: [String] = []
            var labels: [String: String] = [:]
            var slugs: [String: [String: String]] = [:]
            for line in text.components(separatedBy: .newlines) {
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                let slug = parts[0].trimmingCharacters(in: .whitespaces)
                let title = parts[1].trimmingCharacters(in: .whitespaces)
                guard !slug.isEmpty, !title.isEmpty else { continue }
                var matchedEffort: String? = nil
                for e in effortOrder where slug.hasSuffix("-" + e) {
                    matchedEffort = e
                    break
                }
                if let e = matchedEffort {
                    let baseSlug = String(slug.dropLast(e.count + 1))
                    let baseLabel = title.replacingOccurrences(of: #"\s*\((Low|Medium|High|XHigh)\)$"#, with: "", options: [.regularExpression, .caseInsensitive])
                    if labels[baseSlug] == nil { order.append(baseSlug); labels[baseSlug] = baseLabel }
                    slugs[baseSlug, default: [:]][e] = slug
                } else {
                    if labels[slug] == nil { order.append(slug); labels[slug] = title }
                }
            }
            return order.map { id in
                let map = slugs[id] ?? [:]
                let effs = effortOrder.filter { map[$0] != nil }
                return AgentModelFamily(id: id, label: labels[id] ?? id, efforts: effs, slugByEffort: map)
            }
        } catch {
            return []
        }
    }

    nonisolated static func detectConfiguredDefaults(claudeDir: String) -> [String: String] {
        var out: [String: String] = [:]
        let home = NSHomeDirectory()
        if let data = try? Data(contentsOf: URL(fileURLWithPath: claudeDir + "/settings.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           var m = obj["model"] as? String, !m.isEmpty {
            if m.hasPrefix("claude-") { m.removeFirst("claude-".count) }
            if let eff = obj["effortLevel"] as? String, !eff.isEmpty {
                out["claude"] = "\(m) · \(eff)"
            } else {
                out["claude"] = m
            }
        }
        if let txt = try? String(contentsOfFile: home + "/.codex/config.toml", encoding: .utf8) {
            var model = "", effort = ""
            for line in txt.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if model.isEmpty, t.hasPrefix("model"), !t.hasPrefix("model_"),
                   let eq = t.firstIndex(of: "=") {
                    model = t[t.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                } else if effort.isEmpty, t.hasPrefix("model_reasoning_effort"),
                          let eq = t.firstIndex(of: "=") {
                    effort = t[t.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                }
            }
            if !model.isEmpty {
                out["codex"] = effort.isEmpty ? model : "\(model) · \(effort)"
            }
        }
        for path in [home + "/.gemini/antigravity-cli/settings.json", home + "/.gemini/config/settings.json"] {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let m = obj["model"] as? String, !m.isEmpty {
                out["agy"] = m
                break
            }
        }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: home + "/.gemini/settings.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let md = obj["model"] as? [String: Any], let n = md["name"] as? String, !n.isEmpty {
                out["gemini"] = n
            } else if let m = (obj["model"] as? String) ?? (obj["selectedModel"] as? String), !m.isEmpty {
                out["gemini"] = m
            }
        }
        return out
    }
}

/// Reusable menu body for picking an agent's Model, Effort (and Claude Account) — shared by both
/// `MultiAgentPane`'s top bar pills and the footer `AgentPicker` submenus.
struct AgentModelMenuContent: View {
    let agent: Agent
    let dir: String?
    let sessionModel: String?
    @ObservedObject private var catalog = TeamModelCatalog.shared
    @ObservedObject private var claudeAccounts = ClaudeAccounts.shared

    var body: some View {
        let fams = catalog.families(for: agent)
        let sel = catalog.currentSelection(for: agent, dir: dir, sessionModel: sessionModel)
        let activeFam = fams.first { $0.id == sel.familyId } ?? fams.first
        let hasOverride = catalog.override(for: agent.rawValue, dir: dir) != nil

        Section("Model") {
            ForEach(fams) { fam in
                Button {
                    catalog.setModel(fam, for: agent, dir: dir, sessionModel: sessionModel)
                } label: {
                    Text((sel.familyId == fam.id ? "✓ " : "   ") + fam.label)
                }
            }
        }

        if let effs = activeFam?.efforts, !effs.isEmpty {
            Section("Effort") {
                ForEach(effs, id: \.self) { e in
                    Button {
                        catalog.setEffort(e, for: agent, dir: dir, sessionModel: sessionModel)
                    } label: {
                        Text((sel.effort == e ? "✓ " : "   ") + e)
                    }
                }
            }
        }

        if agent == .claude && claudeAccounts.hasMultiple {
            let curAcct = catalog.override(for: "claude", dir: dir)?.account ?? "auto"
            Section("Claude Account") {
                Button {
                    catalog.setClaudeAccount(nil, dir: dir)
                } label: {
                    Text((curAcct == "auto" ? "✓ " : "   ") + "Auto Router (soonest reset)")
                }
                ForEach(claudeAccounts.accounts) { a in
                    Button {
                        catalog.setClaudeAccount(a.id, dir: dir)
                    } label: {
                        Text((curAcct == a.id ? "✓ " : "   ") + "\(a.displayName) — \(a.usageSummary)")
                    }
                }
            }
        }

        if hasOverride {
            Divider()
            Button("Use CLI Default") {
                catalog.clearOverride(for: agent, dir: dir)
            }
        }
    }
}
