import AppKit
import SwiftUI
import KnifeKit

// ─── The sidebar's "+ new project": start one, or pull one from the team's GitHub ───
// Both end the same way: a folder in ~/Code/active, which the sidebar lists, and a tab running claude in it.

enum ProjectSheet: String, Identifiable {
    case create, pull
    var id: String { rawValue }
}

@MainActor
enum NewProject {
    /// The first of the sidebar's built-in roots.
    static var root: String { Projects.builtInRoots[0] }
    static func shown(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    static func ask(_ sheet: ProjectSheet) {
        (AppModel.shared.frontWindow() ?? AppModel.shared.newWindow()).projectSheet = sheet
    }

    /// Any folder on disk, where it is: git init + private GitHub repo, then claude.
    static func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = "Make Project"
        panel.message = "git init + private GitHub repo (via gh), then open with Claude"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        AppModel.shared.adoptFolder(url.path)
    }

    /// A new folder, its private GitHub repo and claude in it. Returns what went wrong, if anything did.
    static func create(_ name: String) -> String? {
        let dir = root + "/" + name
        guard !FileManager.default.fileExists(atPath: dir) else { return "\(shown(dir)) already exists" }
        do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        catch { return error.localizedDescription }
        AppModel.shared.adoptFolder(dir)
        return nil
    }

    // ─── Pull ───

    /// Repo key (owner/name) → its checkout on this Mac, of the projects the sidebar lists.
    static func checkouts() -> [String: String] {
        Dictionary(Projects.list().compactMap { p in Manifest.remote(of: p.path).map { (Manifest.repoKey($0), p.path) } },
                   uniquingKeysWith: { newest, _ in newest })
    }

    /// Where a repo is cloned to: its own name, or owner-name when another project has that one.
    /// nil when both are taken.
    static func destination(for repo: TeamRepo, in root: String) -> String? {
        [repo.name, repo.owner + "-" + repo.name].map { root + "/" + $0 }
            .first { !FileManager.default.fileExists(atPath: $0) }
    }

    /// The tab starts in the home folder and moves into the checkout once it exists. Starting in the
    /// new folder would settle its trust while it's still empty, as a folder of yours, whoever's repo
    /// is about to land in it (FolderTrust).
    static func cloneCommand(_ repo: TeamRepo, to dir: String, then cmd: String) -> String {
        "gh repo clone \(shellQuote(repo.fullName)) \(shellQuote(dir)) && cd \(shellQuote(dir)) && \(cmd)"
    }

    /// Opens the repo's checkout when there is one, else clones it. Returns what went wrong, if anything did.
    static func pull(_ repo: TeamRepo) -> String? {
        if let here = checkouts()[repo.id] { AppModel.shared.dispatchOpen(here, cmd: "claude"); return nil }
        guard let dir = destination(for: repo, in: root) else { return "\(shown(root + "/" + repo.name)) already exists" }
        do { try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true) }
        catch { return error.localizedDescription }
        Projects.touch(dir)
        let wc = AppModel.shared.frontWindow() ?? AppModel.shared.newWindow(withTab: false)
        wc.addTab(TabOptions(cwd: NSHomeDirectory(), cmd: cloneCommand(repo, to: dir, then: ClaudeAccounts.shared.launchCommand()),
                             title: (dir as NSString).lastPathComponent, restoreCmd: ClaudeAccounts.shared.restoreCommand(),
                             lastActivity: Date()))
        return nil
    }
}

/// The team's repos, read with `gh`'s own login: those of the orgs you work under and those people
/// shared with you directly. Kept for the app's life, so the sheet opens with the last list while it refreshes.
@MainActor
final class TeamRepoStore: ObservableObject {
    static let shared = TeamRepoStore()
    @Published private(set) var repos: [TeamRepo] = []
    @Published private(set) var loading = false
    @Published private(set) var problem: String?

    struct Loaded: Sendable { var repos: [TeamRepo]; var problem: String? }

    func refresh() {
        guard !loading else { return }
        loading = true; problem = nil
        Task {
            let got = await Self.load()
            // a failed refresh keeps the list there was
            if !got.repos.isEmpty || got.problem == nil { repos = got.repos }
            problem = got.problem
            loading = false
        }
    }

    /// The 100 last pushed of each: an old employer's org can hold thousands, a minute's worth of
    /// pages. Anything further down can be typed as owner/name.
    nonisolated static func load() async -> Loaded {
        async let shared = list("user/repos?per_page=100&sort=pushed&affiliation=collaborator")
        async let orgsJSON = api("user/orgs?per_page=100")
        guard let mine = await shared, let raw = await orgsJSON,
              let orgs = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [[String: Any]]
        else { return Loaded(repos: [], problem: "couldn’t read GitHub — check you’re online and `gh auth status` says logged in") }
        let config = FolderTrust.config(from: FileManager.default.contents(atPath: NSHomeDirectory() + "/.knife/config.json"),
                                        seedOwners: { [] }).config
        let team = TeamRepo.teamOrgs(orgs.compactMap { $0["login"] as? String }, trusted: config.trustedOwners)
        var lists = [mine], missed: [String] = []
        await withTaskGroup(of: (String, [TeamRepo]?).self) { group in
            for org in team { group.addTask { (org, await list("orgs/\(org)/repos?per_page=100&sort=pushed")) } }
            for await (org, repos) in group {
                if let repos { lists.append(repos) } else { missed.append(org) }
            }
        }
        return Loaded(repos: TeamRepo.merged(lists),
                      problem: missed.isEmpty ? nil : "couldn’t read \(missed.sorted().joined(separator: ", "))")
    }

    nonisolated private static func list(_ path: String) async -> [TeamRepo]? { await api(path).flatMap(TeamRepo.page) }

    /// Manifest.run blocks, so each call gets a dispatch thread rather than one of Swift's few.
    nonisolated private static func api(_ path: String) async -> String? {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: Manifest.run(["gh", "api", path])) }
        }
    }
}

// ─── The sheets ───

struct ProjectSheetView: View {
    let sheet: ProjectSheet
    let close: () -> Void
    @ObservedObject private var store = TeamRepoStore.shared
    @State private var here: [String: String] = [:]

    var body: some View {
        switch sheet {
        case .create:
            CreateProjectView(create: NewProject.create, close: close)
        case .pull:
            PullProjectView(repos: store.repos, loading: store.loading, problem: store.problem, here: Set(here.keys),
                            retry: store.refresh, pull: NewProject.pull, close: close)
                .onAppear { here = NewProject.checkouts(); store.refresh() }
        }
    }
}

struct CreateProjectView: View {
    let create: (String) -> String?
    let close: () -> Void
    @State var typed = ""
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var name: String? { ProjectName.folder(typed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("new project").font(ui(12, bold: true))
            TextField("name", text: $typed)
                .textFieldStyle(.roundedBorder).font(ui(11))
                .focused($focused)
                .onChange(of: typed) { problem = nil }
                .onSubmit(go)
            Text(problem ?? "makes \(NewProject.shown(NewProject.root))/\(name ?? "…") and a private GitHub repo on your account, then starts claude")
                .font(ui(10)).foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("cancel", action: close).keyboardShortcut(.cancelAction)
                Button("create", action: go).keyboardShortcut(.defaultAction).disabled(name == nil)
            }
        }
        .padding(16)
        .frame(width: 380)
        .onAppear { focused = true }
    }

    private func go() {
        guard let name else { return }
        problem = create(name)
        if problem == nil { close() }
    }
}

struct PullProjectView: View {
    let repos: [TeamRepo]
    let loading: Bool
    let problem: String?
    let here: Set<String>   // repo ids already on this Mac
    let retry: () -> Void
    let pull: (TeamRepo) -> String?
    let close: () -> Void
    @State var query = ""
    @State private var failed: String?
    @State private var hover: String?
    @FocusState private var focused: Bool

    /// The list's matches; a full owner/name or link that isn't among them comes first.
    private var rows: [TeamRepo] {
        guard let typed = TeamRepo.typed(query) else { return TeamRepo.matching(query, in: repos) }
        if let known = repos.first(where: { $0.id == typed.id }) { return [known] }
        return [typed] + TeamRepo.matching(query, in: repos)
    }

    var body: some View {
        let rows = rows
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("pull a project from GitHub").font(ui(12, bold: true))
                Spacer()
                if loading { ProgressView().controlSize(.small).scaleEffect(0.7).frame(height: 12) }
            }
            TextField("search your team’s repos, or paste a link", text: $query)
                .textFieldStyle(.roundedBorder).font(ui(11))
                .focused($focused)
                .onChange(of: query) { failed = nil }
                .onSubmit { if let first = rows.first { go(first) } }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { r in row(r, first: r.id == rows.first?.id) }
                    if rows.isEmpty {
                        Text(repos.isEmpty ? (loading ? "reading GitHub…" : "no repos to show") : "no match — owner/name pulls any repo you can open")
                            .font(ui(11)).foregroundStyle(.secondary).padding(8)
                    }
                }
            }
            .frame(height: 300)
            .overlay(Rectangle().stroke(Color.primary.opacity(0.2), lineWidth: 1))
            if let note = failed ?? problem {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(note).font(ui(10)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    if failed == nil { Button("try again", action: retry).font(ui(10)).disabled(loading) }
                }
            }
            HStack {
                Text("clones into \(NewProject.shown(NewProject.root)), then starts claude").font(ui(10)).foregroundStyle(.secondary)
                Spacer()
                Button("cancel", action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 460)
        .onAppear { focused = true }
    }

    private func row(_ r: TeamRepo, first: Bool) -> some View {
        Button { go(r) } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(r.name).font(ui(11, bold: true)).lineLimit(1)
                    Text(r.owner).font(ui(10)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    if here.contains(r.id) { Text("on this Mac").font(ui(10)).foregroundStyle(.secondary) }
                    else if first && !query.isEmpty { Text("↩").font(ui(10)).foregroundStyle(.secondary) }
                }
                if let d = r.description, !d.isEmpty { Text(d).font(ui(10)).foregroundStyle(.secondary).lineLimit(1) }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(hover == r.id ? 0.1 : first && !query.isEmpty ? 0.05 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { hover = r.id } else if hover == r.id { hover = nil } }
        .help(here.contains(r.id) ? "already on this Mac — opens it" : "clone \(r.fullName) and open it")
    }

    private func go(_ r: TeamRepo) {
        failed = pull(r)
        if failed == nil { close() }
    }
}

/// The sidebar's button: a click chooses.
struct NewProjectButton: View, SidebarType {
    @ObservedObject var theme = AppModel.shared.theme

    var body: some View {
        Button {
            PointerMenu.show([("New Project…", { NewProject.ask(.create) }),
                              ("Pull from Team GitHub…", { NewProject.ask(.pull) }),
                              ("Use a Folder on This Mac…", NewProject.pickFolder)])
        } label: {
            HStack(spacing: 6) {
                Text("+").font(ui(12))
                Text("new project").font(ui(theme.user.chromeSizes ? 12.5 : 11))
            }
            .foregroundStyle(labelInk(theme.muted))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("new project: start one ⇧⌘N, or pull one from your team’s GitHub ⇧⌘O")
    }
}
