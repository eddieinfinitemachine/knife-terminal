import SwiftUI
import KnifeKit

/// The default for new tabs: which agent they start, and on which model and effort. Set in Settings (⌘,).
/// The agent is in UserDefaults; the models are an overrides.json like a multi-agent tab's.
@MainActor
enum NewTabs {
    static let key = "newTabStart"
    static let modelsDir = Manifest.dir + "/new-tabs" + (Instance.id.map { "-" + $0 } ?? "")

    static var start: NewTabStart {
        get {
            let d = UserDefaults.standard
            return .saved(d.string(forKey: key), autoClaude: d.object(forKey: "autoClaude") as? Bool ?? true)
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// The agent a new tab starts without asking; nil when it asks or opens a plain shell.
    static var agent: Agent? { start.agent.flatMap(Agent.init) }

    /// The agents a new tab can be set to start.
    static let agents: [Agent] = [.claude, .agy, .codex]

    /// Whether the "+" on a project's group asks. With nothing chosen yet it always has, the old claude switch off included.
    static var projectAsks: Bool { start == .ask || UserDefaults.standard.string(forKey: key) == nil }

    /// " --model opus --effort high" for the default model, or for `model` this once; "" when `agent`
    /// starts on its CLI's own default.
    static func flags(_ agent: Agent, model: AgentModelFamily? = nil) -> String {
        let catalog = TeamModelCatalog.shared
        let o = model.map { catalog.choosing($0, for: agent, dir: modelsDir) } ?? catalog.override(for: agent.rawValue, dir: modelsDir)
        return NewTabStart.arguments(agent: agent.rawValue, model: o?.model, effort: o?.effort)
            .map { " " + shellQuote($0) }.joined()
    }

    /// The model `agent` starts on: "opus · high".
    static func label(_ agent: Agent) -> String {
        TeamModelCatalog.shared.displayLabel(for: agent.rawValue, dir: modelsDir) ?? "its own default"
    }
}

extension Agent {
    /// What a tab types to start this agent on a new chat: on `model`, else the default model for new tabs.
    @MainActor func launchCommand(claudeAccount: String? = nil, model: AgentModelFamily? = nil) -> String {
        self == .claude ? ClaudeAccounts.shared.launchCommand(account: claudeAccount, model: model)
                        : command + NewTabs.flags(self, model: model)
    }
}

/// A "+"'s right-click: a new tab with any agent, on any model, this once. Every agent is one click at the top,
/// the default first; their models are in submenus named for the agent, since agy has Claude models of its own and
/// "Claude Opus" loose in the menu read as Claude Code. A view of its own so it's built with the menu, not on every render of the row.
struct NewTabMenu: View {
    var nyc: (() -> Void)? = nil   // agy on the HQ mini, where there is one
    let start: (_ agent: Agent?, _ model: AgentModelFamily?, _ claudeAccount: String?) -> Void

    var body: some View {
        let first = NewTabs.agent ?? .claude
        let agents = [first] + NewTabs.agents.filter { $0 != first }
        ForEach(agents, id: \.self) { a in Button("New \(a.label) Tab") { start(a, nil, nil) } }
        Divider()
        ForEach(agents, id: \.self) { a in Menu("\(a.label) Model") { models(a) } }
        if ClaudeAccounts.shared.hasMultiple {
            Menu("Claude Account") {
                ForEach(ClaudeAccounts.shared.accounts) { acct in Button(acct.displayName) { start(.claude, nil, acct.id) } }
            }
        }
        if let nyc { Button("agy in NYC", action: nyc) }
        Button("Plain Shell") { start(nil, nil, nil) }
        Divider()
        Button("Change the Default…") { SettingsWindow.shared.show() }
    }

    @ViewBuilder private func models(_ a: Agent) -> some View {
        Button("Default (\(NewTabs.label(a)))") { start(a, nil, nil) }
        ForEach(TeamModelCatalog.shared.families(for: a)) { f in
            Button(a == .agy && f.id.hasPrefix("claude") ? f.label + " (in agy)" : f.label) { start(a, f, nil) }
        }
    }
}

/// The footer's `new tabs:` button: what they start, and the way to Settings.
struct NewTabsFoot: View {
    let paper: Color
    @AppStorage(NewTabs.key) private var raw = ""   // redraws on a change; read through NewTabs
    @ObservedObject private var catalog = TeamModelCatalog.shared

    var body: some View {
        let start = NewTabStart(rawValue: raw) ?? NewTabs.start
        let agent = start.agent.flatMap(Agent.init)
        Button("new tabs: " + (agent.map { a in
            a.rawValue + (catalog.override(for: a.rawValue, dir: NewTabs.modelsDir) == nil ? "" : " · " + NewTabs.label(a))
        } ?? start.rawValue)) { SettingsWindow.shared.show() }
            .buttonStyle(FootButtonStyle(on: agent != nil, paper: paper))
            .help("what a “+” and ⌘T start, and on which model — click to change it in Settings  ⌘,")
    }
}
