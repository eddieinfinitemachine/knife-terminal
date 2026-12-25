import KnifeKit
import SwiftUI

/// Moves a thread to another project or agent.
struct WhereSheet: View {
    var thread: TalkThread
    var working: Bool
    @Environment(ChiefStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var project: TalkProject?
    @State private var runtime: String?
    @State private var search = ""

    var body: some View {
        let all = Words.projects(store.state.machines.values, for: thread)
        let shown = all.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        NavigationStack {
            Form {
                Section("Agent") {
                    ForEach(Words.runtimes, id: \.self) { r in
                        choice(Words.runtime(r) ?? r, picked: r == (runtime ?? thread.runtime)) { runtime = r == thread.runtime ? nil : r }
                    }
                }
                Section {
                    ForEach(shown) { p in
                        choice(p.name, picked: project.map { $0.id == p.id } ?? isCurrent(p)) { project = isCurrent(p) ? nil : p }
                    }
                    if all.isEmpty { Text("Your Macs haven’t shared their projects yet.").foregroundStyle(Color.quietInk) }
                } header: { Text("Project") } footer: {
                    if working { Text("Chief stops what it’s doing and starts again there.") }
                }
            }
            .modifier(ProjectSearch(on: all.count > 12, text: $search))
            .navigationTitle("Project and Agent")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Switch") { store.retarget(thread, project: project, runtime: runtime); dismiss() }.disabled(project == nil && runtime == nil)
                }
            }
        }
        .tint(.ink)
    }

    private func isCurrent(_ p: TalkProject) -> Bool { p.path == thread.projectPath || (thread.projectPath == nil && p.name == thread.projectName) }

    private func choice(_ title: String, picked: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(Color.ink)
                Spacer()
                if picked { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.ink) }
            }
            .contentShape(.rect)
        }
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}

private struct ProjectSearch: ViewModifier {
    var on: Bool
    @Binding var text: String
    func body(content: Content) -> some View {
        if on { content.searchable(text: $text, prompt: "Search projects") } else { content }
    }
}

struct SettingsView: View {
    @Environment(ChiefStore.self) private var store
    @Environment(Alerts.self) private var alerts
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Notifications", isOn: Binding(get: { alerts.isOn && !alerts.blocked }, set: { on in Task { await alerts.setOn(on) } }))
                        .disabled(alerts.blocked)
                    if alerts.blocked { Button("Allow in Settings") { SystemSettings.open() } }
                    if let p = alerts.problem { Text(p).font(.subheadline).foregroundStyle(Color.quietInk) }
                } footer: {
                    Text(alerts.blocked ? "Notifications are off for Chief in this iPhone’s Settings." : "When Chief needs you, or something is finished. Silent.")
                }
                Section {
                    let macs = store.state.machines.values.filter { $0.role != .off }.sorted { ($0.role == .primary ? 0 : 1, $0.id) < ($1.role == .primary ? 0 : 1, $1.id) }
                    ForEach(macs) { m in
                        LabeledContent {
                            Text(m.lastSeen, format: .relative(presentation: .named)).foregroundStyle(Color.quietInk)
                        } label: {
                            Text(m.displayName)
                            Text(m.role == .primary ? "Does the work" : "Steps in when the MacBook is asleep").font(.subheadline)
                        }
                    }
                    if macs.isEmpty { Text("No Mac has checked in yet.").foregroundStyle(Color.quietInk) }
                } header: { Text("Macs, Last Seen") } footer: {
                    Text(store.phone.signedIn ? "Your voice stays on this iPhone. Only the words are sent, through your iCloud." : "This iPhone isn’t signed in to iCloud, so it can’t reach your Macs.")
                }
            }
            .navigationTitle("Settings")
            .toolbarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close", systemImage: "xmark") { dismiss() } } }
        }
        .tint(.ink)
        .task { await alerts.refreshPermission() }
    }
}
