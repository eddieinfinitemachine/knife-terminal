import AppKit
import SwiftUI
import KnifeKit

// ─── Knife Terminal › Settings… (⌘,) ───

@MainActor
final class SettingsWindow {
    static let shared = SettingsWindow()
    static let width: CGFloat = 460
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView().frame(width: Self.width)))
            w.styleMask = [.titled, .closable]
            w.title = "Settings"; w.isReleasedWhenClosed = false
            w.center(); window = w
        }
        window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
}

struct SettingsView: View {
    @AppStorage(NewTabs.key) private var raw = ""   // redraws on a change; read through NewTabs
    @AppStorage(TabGroups.sortKey) private var sortRaw = ""   // redraws on a change; read through TabGroups
    @AppStorage(Watcher.key) private var nameWatches = false
    @AppStorage("typePanel") private var typePanel = false
    @AppStorage(SecondLook.key) private var secondLook = false
    @ObservedObject private var catalog = TeamModelCatalog.shared

    var body: some View {
        Form {
            Section {
                Picker("Start with", selection: Binding(get: { NewTabStart(rawValue: raw) ?? NewTabs.start }, set: { NewTabs.start = $0 })) {
                    ForEach(NewTabs.agents, id: \.self) { a in Text(a.label).tag(NewTabStart(rawValue: a.rawValue) ?? .ask) }
                    Divider()
                    Text("Plain shell").tag(NewTabStart.shell)
                    Text("Ask each time").tag(NewTabStart.ask)
                }
            } header: {
                Text("New tabs")
            } footer: {
                note("What a click on a project’s +, on “+ new tab” and ⌘T open. Right-click a + to use another agent or model for one tab.")
            }
            Section {
                Picker("Sort tab groups", selection: Binding(
                    get: { TabGroupSort(rawValue: sortRaw) ?? TabGroups.sort },
                    set: { AppModel.shared.setTabGroupSort($0) })) {
                    ForEach(TabGroupSort.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Click a project’s name to", selection: $nameWatches) {
                    Text("Open its Chief").tag(false)
                    Text("Watch it with Claude").tag(true)
                }
                Toggle("Check finished chats for requests", isOn: $secondLook)
            } header: {
                Text("Sidebar")
            } footer: {
                note("How repo groups are ordered under active and dormant. Your folders, and the tabs inside any group, always stay in your manual order. Watch it with Claude: a session that follows the project’s live tabs and tells you about conflicts and insights. Check finished chats: a chat that ends on a question says “needs you”. With this on, Claude Haiku also reads the other finished chats, to catch ones that leave you something to do without asking.")
            }
            Section {
                ForEach(NewTabs.agents, id: \.self) { AgentModelRows(agent: $0) }
            } header: {
                Text("Models")
            } footer: {
                note("Used by every new chat with that agent, including ones started by Chief or from your phone. A resumed chat keeps its own model.")
            }
            Section {
                LinearKeyRow()
            } header: {
                Text("Linear")
            } footer: {
                note("Rest the pointer on an issue’s name in a terminal, like ENG-123, to see what it is. Click it to open it in Linear. In Linear, go to Settings › Account › Security & Access and make a personal API key with only the Read permission. It’s kept in this Mac’s Keychain.")
            }
            Section("Appearance") {
                LabeledContent("Fonts, sizes, colors and icons") { Button("Typography…") { typePanel = true } }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Right-click "Sort Groups" submenu on tier and repo headers: its own view so @AppStorage
/// redraws only the menu, not the sidebar.
struct TabGroupSortMenu: View {
    @AppStorage(TabGroups.sortKey) private var raw = ""

    var body: some View {
        Picker("Sort Groups", selection: Binding(
            get: { TabGroupSort(rawValue: raw) ?? TabGroups.sort },
            set: { AppModel.shared.setTabGroupSort($0) })) {
            ForEach(TabGroupSort.allCases, id: \.self) { Text($0.label).tag($0) }
        }
    }
}

/// An agent's model, and its effort once a model is chosen: the CLI's own default brings its own.
private struct AgentModelRows: View {
    let agent: Agent
    @ObservedObject private var catalog = TeamModelCatalog.shared

    var body: some View {
        let dir = NewTabs.modelsDir, families = catalog.families(for: agent)
        let chosen = catalog.override(for: agent.rawValue, dir: dir) != nil
        let sel = catalog.currentSelection(for: agent, dir: dir)
        let family = chosen ? families.first { $0.id == sel.familyId } : nil
        Picker(agent.label, selection: Binding(
            get: { chosen ? sel.familyId ?? "" : "" },
            set: { id in
                if let f = families.first(where: { $0.id == id }) { catalog.setModel(f, for: agent, dir: dir) }
                else if id.isEmpty { catalog.clearOverride(for: agent, dir: dir) }
            })) {
            Text("CLI default" + (catalog.defaults[agent.rawValue].map { " (\($0))" } ?? "")).tag("")
            Divider()
            // a chosen model the CLI no longer lists
            if chosen, family == nil, let id = sel.familyId, !id.isEmpty { Text(id).tag(id) }
            ForEach(families) { Text($0.label).tag($0.id) }
        }
        if let family, !family.efforts.isEmpty {
            Picker("Effort", selection: Binding(get: { sel.effort ?? "" }, set: { catalog.setEffort($0, for: agent, dir: dir) })) {
                ForEach(family.efforts, id: \.self) { Text($0).tag($0) }
            }
            .padding(.leading, 16)
        }
    }
}
