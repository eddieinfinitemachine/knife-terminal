import SwiftUI
import KnifeKit

// ─── "Organize Tabs…": Claude proposes folders, you change what you like, then it's applied ───
// One Sonnet call when the sheet opens, with the tabs' names and projects (TabOrganizer). Nothing moves
// until Apply, tabs you placed yourself aren't offered for moving, and View › Undo Organize Tabs puts it all back.

struct OrganizeRow: Identifiable, Equatable {
    let id: Int
    let name: String
    let project: String
    var lastRequest: String? = nil
    var folder: String? = nil   // the name of the folder it's in
    var placed = false          // by hand: stays, and isn't sent as one to sort
}

struct OrganizePlan: Equatable {
    struct Folder: Identifiable, Equatable { let id: Int; var name: String; let isNew: Bool }
    private(set) var rows: [OrganizeRow]
    private(set) var folders: [Folder]
    private(set) var at: [Int: Int]          // tab id → Folder id
    private(set) var byHand: Set<Int> = []

    /// The folders as they are, then the proposal over them: a tab it doesn't mention stays where it is.
    init(rows: [OrganizeRow], existing: [String], proposal: [TabOrganizer.Group]) {
        self.rows = rows
        folders = existing.enumerated().map { Folder(id: $0, name: $1, isNew: false) }
        at = [:]
        for r in rows { if let f = r.folder, let i = existing.firstIndex(of: f) { at[r.id] = i } }
        let free = Set(rows.filter { !$0.placed }.map(\.id))
        for g in proposal {
            let id = folders.first { $0.name == g.name }?.id ?? folders.count
            if id == folders.count { folders.append(Folder(id: id, name: g.name, isNew: true)) }
            for t in g.ids where free.contains(t) { at[t] = id }
        }
    }

    func rows(in folder: Int?) -> [OrganizeRow] { rows.filter { at[$0.id] == folder } }
    mutating func move(_ tab: Int, to folder: Int?) { at[tab] = folder; byHand.insert(tab) }
    mutating func rename(_ folder: Int, to name: String) { if let i = folders.firstIndex(where: { $0.id == folder }) { folders[i].name = name } }

    /// What to apply: each folder's name and the tabs in it, empty ones left out.
    var result: [(name: String, ids: [Int])] {
        folders.map { f in (f.name.trimmingCharacters(in: .whitespaces), rows(in: f.id).map(\.id)) }.filter { !$0.0.isEmpty && !$0.1.isEmpty }
    }
    var moves: Int { rows.filter { r in at[r.id].flatMap { i in folders.first { $0.id == i }?.name } != r.folder }.count }
}

@MainActor
enum OrganizeTabs {
    static func rows(_ controller: KnifeWindowController) -> [OrganizeRow] {
        controller.sidebarOrder.filter { !$0.isWatcher }.map { t in
            let label = TabGroups.label(title: t.title, context: t.context, groupName: t.repoGroup.name)
            return OrganizeRow(id: t.id, name: [label.name, label.context].compactMap { $0 }.joined(separator: " | "),
                               project: t.repoGroup.name, lastRequest: t.context == nil ? t.lastPrompt : nil,
                               folder: TabFolders.list[t.opts.folder]?.name, placed: t.opts.placed)
        }
    }

    /// Blocks for the length of the call: off the main thread. Nothing of the user's setup is loaded, as in RecapStore.write.
    nonisolated static func propose(_ rows: [OrganizeRow], existing: [String], dir: String) -> [TabOrganizer.Group]? {
        let free = rows.filter { !$0.placed }
        guard !free.isEmpty else { return [] }
        let items = free.enumerated().map { TabOrganizer.Item(id: $0 + 1, project: $1.project, name: $1.name, lastRequest: $1.lastRequest, folder: $1.folder) }
        let prompt = TabOrganizer.prompt(items, folders: existing.map { f in (f, rows.filter { $0.placed && $0.folder == f }.map(\.name)) })
        let argv = ["claude", "-p", "--model", "sonnet", "--no-session-persistence", "--strict-mcp-config",
                    "--tools", "", "--disable-slash-commands", "--setting-sources", "",
                    "--system-prompt", TabOrganizer.system, "--output-format", "text"]
        let env = Instance.claudeConfigDir.map { ["CLAUDE_CONFIG_DIR": $0] } ?? [:]
        return Manifest.run(argv, cwd: dir, timeout: 90, stdin: Data(prompt.utf8), env: env)
            .flatMap { TabOrganizer.parse($0, ids: items.map(\.id), existing: existing) }?
            .map { TabOrganizer.Group(name: $0.name, ids: $0.ids.map { free[$0 - 1].id }) }
    }
}

struct OrganizeTabsSheet: View {
    let controller: KnifeWindowController
    let close: () -> Void
    @State private var plan: OrganizePlan?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        OrganizeTabsView(plan: $plan, failed: failed, retry: { failed = false; attempt += 1 }, apply: {
            if let plan { controller.organize(plan.result, byHand: plan.byHand) }
            close()
        }, close: close)
        .task(id: attempt) {
            let rows = OrganizeTabs.rows(controller), existing = TabFolders.list.folders.map(\.name), dir = Manifest.dir + "/recap"
            let got = await Task.detached(priority: .userInitiated) { OrganizeTabs.propose(rows, existing: existing, dir: dir) }.value
            guard !Task.isCancelled else { return }
            if let got { plan = OrganizePlan(rows: rows, existing: existing, proposal: got) } else { failed = true }
        }
    }
}

struct OrganizeTabsView: View {
    @Binding var plan: OrganizePlan?
    let failed: Bool
    let retry: () -> Void
    let apply: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("organize tabs").font(ui(12, bold: true))
            Text("Claude’s suggestion. Rename a folder or move a tab, then apply. Tabs you’ve already placed yourself stay where they are.")
                .font(ui(10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Group {
                if let plan { list(plan) }
                else {
                    VStack(spacing: 8) {
                        if failed {
                            Text("couldn’t get a suggestion").font(ui(11))
                            Text("check that `claude` is signed in and you’re online").font(ui(10)).foregroundStyle(.secondary)
                            Button("try again", action: retry)
                        } else {
                            ProgressView().controlSize(.small)
                            Text("reading your tabs’ names…").font(ui(11)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: 440)
            .overlay(Rectangle().stroke(Color.primary.opacity(0.2), lineWidth: 1))
            HStack {
                if let plan {
                    Text(plan.moves == 0 ? "nothing to move" : "\(plan.moves) \(plan.moves == 1 ? "tab moves" : "tabs move"). You can undo this from the View menu.")
                        .font(ui(10)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("cancel", action: close).keyboardShortcut(.cancelAction)
                Button("apply", action: apply).keyboardShortcut(.defaultAction).disabled((plan?.moves ?? 0) == 0)
            }
        }
        .padding(16)
        .frame(width: 520)
    }

    private func list(_ p: OrganizePlan) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(p.folders) { f in
                    let rows = p.rows(in: f.id)
                    HStack(spacing: 6) {
                        if f.isNew {
                            TextField("name", text: Binding(get: { plan?.folders.first { $0.id == f.id }?.name ?? "" }, set: { plan?.rename(f.id, to: $0) }))
                                .textFieldStyle(.roundedBorder).font(ui(11, bold: true)).frame(width: 220)
                        } else {
                            Text(f.name).font(ui(11, bold: true))
                        }
                        Text("\(rows.count)").font(ui(10)).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if f.isNew { Text("new").font(ui(10)).foregroundStyle(.secondary) }
                    }
                    .padding(.top, 12).padding(.bottom, 3)
                    ForEach(rows) { row($0, in: p) }
                }
                let rest = p.rows(in: nil)
                if !rest.isEmpty {
                    HStack(spacing: 6) {
                        Text("no folder").font(ui(11, bold: true))
                        Text("\(rest.count)").font(ui(10)).foregroundStyle(.secondary)
                        Text("listed under their projects, as now").font(ui(10)).foregroundStyle(.secondary)
                    }
                    .padding(.top, 14).padding(.bottom, 3)
                    ForEach(rest) { row($0, in: p) }
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ r: OrganizeRow, in p: OrganizePlan) -> some View {
        HStack(spacing: 8) {
            Text(r.name).font(ui(11)).lineLimit(1).truncationMode(.tail).help(r.name).layoutPriority(1)
            Text(r.project).font(ui(10)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            if r.placed {
                Text("placed by you").font(ui(10)).foregroundStyle(.secondary).fixedSize()
            } else {
                Menu("move") {
                    ForEach(p.folders.filter { $0.id != p.at[r.id] }) { f in Button(f.name) { plan?.move(r.id, to: f.id) } }
                    if p.at[r.id] != nil { Divider(); Button("No Folder") { plan?.move(r.id, to: nil) } }
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).font(ui(10)).foregroundStyle(.secondary).fixedSize()
                .accessibilityLabel("Move \(r.name)")
            }
        }
        .padding(.leading, 10).padding(.vertical, 2)
    }
}

/// "Organize Tabs…" and its undo, for the tier and folder headers' right-click.
struct OrganizeMenuItems: View {
    @ObservedObject var controller: KnifeWindowController
    var body: some View {
        Button("Organize Tabs…") { controller.organizing = true }
        if controller.organizeUndo != nil { Button("Undo Organize Tabs") { controller.undoOrganize() } }
    }
}
