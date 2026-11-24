import SwiftUI
import KnifeKit

struct SessionListView: View {
    @EnvironmentObject var store: MirrorStore
    @Environment(\.colorScheme) private var scheme
    private var theme: TermTheme { .current(scheme) }
    @State private var query = ""
    /// tab id → one line of what it last said; rebuilt after each sync, not per row,
    /// so scrolling never decodes a transcript.
    @State private var snippets: [String: String] = [:]
    @AppStorage("knife.pushAlerts") private var pushAlerts = false
    @State private var selected: String?   // the open session; drives the push (stack) or the detail column (split)
    @State private var landscape = false
    @State private var columns = NavigationSplitViewVisibility.all
    @Environment(\.horizontalSizeClass) private var hSize
    @State private var request = ""

    private var q: String { query.trimmingCharacters(in: .whitespaces).lowercased() }

    private var filteredTabs: [MirroredTab] {
        guard !q.isEmpty else { return store.tabs }
        return store.tabs.filter { $0.title.lowercased().contains(q) || ($0.cwd ?? "").lowercased().contains(q) }
    }

    /// Recent projects with no live tab on the Mac.
    private var closedProjects: [ProjectRef] {
        let closed = store.projects.filter { p in !store.tabs.contains { $0.cwd == p.path } }
        guard !q.isEmpty else { return closed }
        return closed.filter { $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q) }
    }

    // ─── Grouping: the sessions that want you, first ───

    private enum Group: String, CaseIterable {
        case needsInput = "needs input", working = "working", idle = "idle"
    }

    private func group(of tab: MirroredTab) -> Group {
        tab.attention ? .needsInput : (tab.working ? .working : .idle)
    }

    private var grouped: [(Group, [MirroredTab])] {
        Group.allCases.compactMap { g in
            let rows = filteredTabs.filter { group(of: $0) == g }
            return rows.isEmpty ? nil : (g, rows)
        }
    }

    private var syncStatus: String {
        let last = store.lastSync.map { "last sync \($0.formatted(date: .omitted, time: .shortened))" } ?? "never synced"
        if let e = store.syncError { return "\(e) · \(last)" }
        return last
    }

    var body: some View {
        // One view for both layouts: a split view collapses to a plain stack when the width is
        // compact, so the size class it sees is regular only on a wide screen held sideways
        // (iPhone Duo unfolded, Pro Max, iPad) — upright it stays the single column it always was.
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: $selected) {
                Section {
                    HStack(alignment: .bottom, spacing: 8) {
                        ComposeField(text: $request, placeholder: "dictate or type a request…", maxLines: 6, prose: true) {
                            store.postJob(request); request = ""
                        }
                        if store.pendingJob {
                            ProgressView().controlSize(.small)
                        } else {
                            Button { store.postJob(request); request = "" } label: {
                                Text("send").font(mono(11, bold: true)).foregroundStyle(request.isEmpty ? .secondary : theme.accent.color)
                            }
                            .buttonStyle(.plain).disabled(request.isEmpty)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowSeparator(.hidden)
                } header: {
                    Text("ask — routed to a project, run on your Mac").font(ui(12)).foregroundStyle(.secondary)
                }
                if store.tabs.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("no live sessions").font(ui(15)).foregroundStyle(.secondary)
                            Text("open Knife Terminal on your Mac").font(ui(13)).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                        .listRowSeparator(.hidden)
                    } header: {
                        Text("sessions").font(ui(12)).foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(grouped, id: \.0) { group, rows in
                        Section {
                            ForEach(rows) { tab in
                                NavigationLink(value: tab.id) {
                                    SessionRow(tab: tab, repo: repo(of: tab), snippet: snippets[tab.id],
                                               machine: store.machines.count > 1 ? TabIds.machine(of: tab.tabId, among: store.machines) : nil)
                                }
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        store.closeTab(tab)
                                    } label: {
                                        Text(tab.share == nil ? "close" : "leave").font(ui(13))
                                    }
                                }
                            }
                        } header: {
                            HStack(spacing: 5) {
                                Text(group.rawValue)
                                    .foregroundStyle(group == .needsInput ? theme.attention.color : Color.secondary)
                                Text("\(rows.count)").foregroundStyle(.tertiary)
                            }
                            .font(ui(12))
                        }
                    }
                }
                if !closedProjects.isEmpty {
                    Section {
                        ForEach(closedProjects) { p in
                            ProjectRow(project: p, pending: store.pendingOpens.contains(p.path), machines: store.machines,
                                       open: { agent in store.openProject(p, agent: agent) },
                                       setRunOn: { tag in store.setRunOn(p, tag) })
                        }
                    } header: {
                        Text("projects").font(ui(12)).foregroundStyle(.secondary)
                    } footer: {
                        Text("tap to open on your Mac").font(ui(11)).foregroundStyle(.tertiary)
                    }
                }
                Section {
                    Toggle(isOn: $pushAlerts) {
                        Text("push when a session needs you").font(ui(13))
                    }
                    .tint(theme.accent.color)
                    .onChange(of: pushAlerts) { _, on in store.setAlerts(on) }
                }
                Section {
                    VStack(spacing: 6) {
                        Text(syncStatus).font(ui(12))
                            .foregroundStyle(store.syncError == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(theme.attention.color))
                            .multilineTextAlignment(.center)
                        Link("cwandt.com", destination: URL(string: "https://cwandt.com")!)
                            .font(ui(12)).foregroundStyle(theme.accent.color)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(theme.background.color)
            .toolbarBackground(theme.background.color, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "search sessions + projects")
            .navigationTitle("Knife Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("Knife Terminal").font(ui(15, bold: true))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.refresh() }
                    } label: { Text("sync").font(ui(13)) }
                }
                .inVerticalBar()
            }
            .refreshable { await store.refresh() }
        } detail: {
            // not wrapped in a lookup: a tab that leaves the list while open used to leave a blank
            // screen here; the detail view says "session closed on the Mac" itself
            if let selected {
                SessionDetailView(tabRecordName: selected).id(selected) // fresh draft + scroll per session
            } else {
                Text("pick a session").font(ui(13)).foregroundStyle(.secondary)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .environment(\.horizontalSizeClass, hSize == .regular && landscape ? .regular : .compact)
        // the whole window, so the keyboard coming up cannot make an upright screen look sideways
        .background {
            Color.clear.ignoresSafeArea()
                .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { landscape = $0 }
        }
        .tint(theme.accent.color)
        .onAppear {
            if DemoData.enabled, DemoData.openFirstTab, let first = DemoData.tabs.first {
                selected = first.id
            }
        }
        // when the list changes, not on lastSync: that now moves at most every 30 s, and a sync
        // that brings nothing new no longer republishes the tabs
        .onReceive(store.$tabs) { rebuildSnippets($0) }
    }

    /// The repo a session runs in, for the caption over its title: the deepest known
    /// project holding its folder, else the folder's own name (a worktree counts as its
    /// main checkout). Nil when the title already says it.
    private func repo(of tab: MirroredTab) -> String? {
        guard var cwd = tab.cwd, !cwd.isEmpty else { return nil }
        for marker in ["/.claude/worktrees/", "/.worktrees/"] {
            if let r = cwd.range(of: marker) { cwd = String(cwd[..<r.lowerBound]) }
        }
        let owner = store.projects
            .filter { cwd == $0.path || cwd.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
        let name = owner?.name ?? (cwd as NSString).lastPathComponent
        guard !name.isEmpty, name != "/" else { return nil }
        // titles lead with a status glyph ("✳ knife-terminal"); compare what follows it
        let title = tab.title.drop { !$0.isLetter && !$0.isNumber }
        return title.caseInsensitiveCompare(name) == .orderedSame ? nil : name
    }

    /// The last thing each session said — Claude's newest reply, or the tool it
    /// is running if it hasn't spoken since.
    private func rebuildSnippets(_ tabs: [MirroredTab]) {
        var out: [String: String] = [:]
        for tab in tabs {
            guard let msgs = ChatTranscript.decode(tab.chat),
                  let last = msgs.last(where: { $0.kind == .assistant || $0.kind == .tool })
            else { continue }
            let flat = last.text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !flat.isEmpty else { continue }
            out[tab.id] = last.kind == .tool ? "› " + flat : flat
        }
        snippets = out
    }
}

extension ToolbarContent {
    /// iPhone Duo cover screen (iOS 27.1+): the system keeps a vertical bar down the trailing edge,
    /// under the camera and clock. Items marked this way sit there with the back button and leave
    /// the top bar to the title; everywhere else they stay in the top bar.
    @ToolbarContentBuilder func inVerticalBar() -> some ToolbarContent {
        if #available(iOS 27.1, *) { axisBehavior(.verticalPreferred) } else { self }
    }
}

/// Tells SwiftUI whether the system has a vertical bar here — UIKit knows (a trait), SwiftUI has
/// no environment value for it. Changes when the phone folds or unfolds.
struct VerticalBarProbe: UIViewRepresentable {
    @Binding var present: Bool

    final class Probe: UIView {
        var report: (Bool) -> Void = { _ in }
        override func didMoveToWindow() { super.didMoveToWindow(); check() }
        func check() {
            guard #available(iOS 27.1, *) else { return }
            let now = traitCollection.verticalBarEdge != .unspecified
            DispatchQueue.main.async { self.report(now) } // not during a view update
        }
    }

    func makeUIView(context: Context) -> Probe {
        let v = Probe()
        if #available(iOS 27.1, *) {
            v.registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) { (v: Probe, _) in v.check() }
        }
        return v
    }
    func updateUIView(_ v: Probe, context: Context) { v.report = { if present != $0 { present = $0 } } }
}

struct ProjectRow: View {
    let project: ProjectRef
    let pending: Bool
    let machines: [String]
    let open: (String) -> Void   // "claude" | "codex"
    @Environment(\.colorScheme) private var scheme
    private var theme: TermTheme { .current(scheme) }
    let setRunOn: (String?) -> Void   // machine | "cloud" | nil = the executor

    private var cloud: Bool { project.runOn == "cloud" }

    var body: some View {
        HStack(spacing: 8) {
            Text(Emoji.forPath(project.path))
            Text(project.name).font(ui(15)).lineLimit(2)
            if let w = project.runOn { Text(w).font(ui(11)).foregroundStyle(.secondary).lineLimit(1) }
            Spacer(minLength: 8)
            if pending {
                ProgressView().controlSize(.small)
            } else {
                Menu {
                    if !cloud {
                        Button("open with Claude Code") { open("claude") }
                        Button("open with Codex") { open("codex") }
                    }
                    Menu("run jobs on" + (project.runOn.map { " (\($0))" } ?? "")) {
                        Button("auto — the executor") { setRunOn(nil) }
                        ForEach(machines, id: \.self) { m in Button(m) { setRunOn(m) } }
                        Button("cloud — the Claude app, not Knife") { setRunOn("cloud") }
                    }
                } label: {
                    Text(cloud ? "cloud ▾" : "open ▾").font(ui(13)).foregroundStyle(theme.accent.color)
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { if !pending && !cloud { open("claude") } } // row tap = Claude, the default agent; cloud projects live in the Claude app
    }
}

struct SessionRow: View {
    let tab: MirroredTab
    var repo: String? = nil      // the project folder, over the title
    let snippet: String?
    var machine: String? = nil   // which Mac runs it, when there is more than one
    @State private var pulse = false
    @Environment(\.colorScheme) private var scheme
    private var theme: TermTheme { .current(scheme) }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(tab.attention ? theme.attention.color : (tab.working ? theme.accent.color : .clear))
                .frame(width: 7, height: 7)
                .padding(.top, 6)
                .opacity(isPulsing && pulse ? 0.25 : 1)
                .animation(isPulsing ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : .default, value: pulse)
                .onAppear { pulse = isPulsing }
                .onChange(of: isPulsing) { _, now in pulse = now }
            Text(tab.emoji)
            VStack(alignment: .leading, spacing: 3) {
                if let repo { Text(repo).font(ui(11)).foregroundStyle(.secondary).lineLimit(1) }
                // Titles run long ("✳ Website interactivity and launch dates") — two
                // lines rather than a cut-off one; the group header carries the status.
                Text(tab.title).font(ui(15, bold: tab.attention)).lineLimit(2)
                if tab.share != nil { Text("shared with you").font(ui(11)).foregroundStyle(theme.accent.color) }
                if let snippet {
                    Text(snippet).font(ui(12)).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 6) {
                    Text(relative(tab.updatedAt))
                    if let machine, tab.share == nil { Text(machine) }
                }
                .font(ui(11)).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
    }

    private var isPulsing: Bool { tab.working && !tab.attention }

    private func relative(_ d: Date) -> String {
        let s = Int(-d.timeIntervalSinceNow)
        if s < 5 { return "now" }
        if s < 60 { return "\(s)s ago" }
        if s < 3600 { return "\(s / 60)m ago" }
        return "\(s / 3600)h ago"
    }
}
