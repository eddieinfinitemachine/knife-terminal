import SwiftUI
import AppKit
import KnifeKit
import UniformTypeIdentifiers

extension Notification.Name {
    static let knifeFocusSearch = Notification.Name("knife.focusSearch")
    static let knifeChatFind = Notification.Name("knife.chatFind") // object: window controller; userInfo["action"]: NSTextFinder.Action
    static let knifeToggleSidebar = Notification.Name("knife.toggleSidebar")
    static let knifeChatInsert = Notification.Name("knife.chatInsert") // object: window controller; userInfo["text"]: String
}

// Chrome type: Helvetica Now Text (system-installed), or the style's chrome font where it names
// one; the terminal grid stays monospace.
@MainActor
func ui(_ size: CGFloat, bold: Bool = false) -> Font {
    let f = AppModel.shared.theme.user.chromeFont ?? ("HelveticaNowText-Regular", "HelveticaNowText-Medium")
    return Font.custom(bold ? f.bold : f.regular, size: size)
}

// Upstream's chat view and git panel are set in Space Mono.
@MainActor
func mono(_ size: CGFloat, bold: Bool = false) -> Font {
    let user = AppModel.shared.theme.user
    let allowBold = bold && user.boldText
    if let f = user.chromeFont {
        return NSFont(name: f.regular, size: size) != nil
            ? Font.custom(allowBold ? f.bold : f.regular, size: size)
            : .system(size: size, weight: allowBold ? .medium : .regular)
    }
    return Font.custom(allowBold ? "Space Mono Bold" : "Space Mono", size: size)
}

// Secondary/tertiary labels render grey — vetoed on dark for a no-grey-on-black
// user style, where they become the style's replacement color (or primary).
extension ThemeManager {
    private func hexColor(_ hex: UInt32) -> AnyShapeStyle {
        AnyShapeStyle(Color(red: Double((hex >> 16) & 0xff) / 255,
                            green: Double((hex >> 8) & 0xff) / 255,
                            blue: Double(hex & 0xff) / 255))
    }
    private var greyLift: AnyShapeStyle {
        user.greyReplacementHex.map(hexColor) ?? AnyShapeStyle(.primary)
    }
    var muted: AnyShapeStyle {
        user.greyOnBlack || !isDark ? AnyShapeStyle(.secondary) : greyLift
    }
    var faint: AnyShapeStyle {
        user.greyOnBlack || !isDark ? AnyShapeStyle(.tertiary) : greyLift
    }
    // Shell list: where greys are vetoed, the one loud color belongs to the
    // ACTIVE shell (accent active over plain siblings); the house style keeps
    // bold-primary active over grey inactive.
    var tabActive: AnyShapeStyle {
        guard !user.greyOnBlack, isDark, let hex = user.accentHex else { return AnyShapeStyle(.primary) }
        return hexColor(hex)
    }
    var tabInactive: AnyShapeStyle {
        user.greyOnBlack || !isDark ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
    }
}

struct ContentView: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var theme = AppModel.shared.theme
    @AppStorage("sidebarCollapsed") private var collapsed = false
    @AppStorage("sideWidth") private var sideWidth: Double = 220
    @AppStorage("gitPanel") private var gitPanel = false
    @AppStorage("usagePanel") private var usagePanel = false
    @AppStorage("typePanel") private var typePanel = false
    @AppStorage("chatView") private var chatView = false
    @AppStorage("tasksView") private var tasksView = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if !collapsed {
                    SidebarView(controller: controller)
                        .frame(width: max(160, min(480, sideWidth)))
                    Rectangle()
                        .fill(Typography.shared.sidebarLine)
                        .frame(width: 1)
                        .overlay(
                            Rectangle().fill(Color.clear).frame(width: 7)
                                .contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { v in sideWidth = max(160, min(480, v.location.x)) })
                                // set(), not push/pop: an unmatched pop when the view redraws mid-hover
                                // leaves the wrong cursor stuck app-wide
                                .onContinuousHover { phase in
                                    if case .active = phase { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
                                }
                        )
                }
                VStack(spacing: 0) {
                    // the zach style's chat header; the pane below gets the rest of the height
                    if theme.user.chatHeader, !controller.showBoard, !controller.showChief, !tasksView, let tab = controller.activeTab {
                        ZachChatHeader(tab: tab).id(tab.id)
                    }
                    Group {
                        if controller.showChief {
                            ChiefView(controller: controller)
                        } else if tasksView {
                            BoardPane(controller: controller)
                        } else if controller.showBoard {
                            BoardView(controller: controller)
                        } else if let tab = controller.activeTab {
                            ActiveTabPane(controller: controller, tab: tab, chatView: chatView, paper: bg)
                                .id(tab.id)
                        } else {
                            TerminalPane(controller: controller)
                                .padding(.leading, 6)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .trailing) { if !controller.showBoard && !controller.showChief && !tasksView { PromptRail(controller: controller) } } // floats: no reflow
                    if usagePanel { UsagePanel(controller: controller) }
                }
                if gitPanel {
                    Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1)
                    GitPanel(controller: controller).frame(width: 280)
                }
                if typePanel {
                    Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1)
                    TypographyPanel().frame(width: 280)
                }
            }
            FooterBar(controller: controller)
        }
        .background(bg)
        .ignoresSafeArea()
        // here, not in the sidebar: the menu's shortcuts work with the sidebar hidden
        .sheet(item: $controller.projectSheet) { sheet in
            ProjectSheetView(sheet: sheet, close: { controller.projectSheet = nil })
        }
        .sheet(isPresented: $controller.organizing) {
            OrganizeTabsSheet(controller: controller, close: { controller.organizing = false })
        }
    }

    private var bg: Color { Color(nsColor: theme.nsColor(theme.current.background)) }
}

/// Observes the active tab directly so toggling `tab.agents` or `tab.showRawTerminal` immediately
/// switches between MultiAgentPane, ChatPane, and TerminalPane without needing a tab switch.
private struct ActiveTabPane: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var tab: TabModel
    let chatView: Bool
    let paper: Color

    var body: some View {
        if tab.isMultiAgent && !tab.showRawTerminal {
            MultiAgentPane(controller: controller, tab: tab)
        } else if !tab.isMultiAgent && chatView {
            ChatPane(controller: controller, tab: tab)
        } else {
            TerminalPane(controller: controller)
                .padding(.leading, 6) // keep TUI list bullets off the separator line
                .overlay(alignment: .top) { if !tab.isMultiAgent { StickyPromptStrip(controller: controller, tab: tab, position: tab.view.promptPosition) } }
                .overlay(alignment: .bottomLeading) {
                    if tab.opts.guest != nil { RemoteNote(tab: tab, paper: paper) }
                }
                .overlay(alignment: .topTrailing) {
                    if tab.isMultiAgent {
                        Button {
                            tab.showRawTerminal = false
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "person.2")
                                    .font(.system(size: 10.5))
                                Text("Team View")
                                    .font(ui(11, bold: true))
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(paper)
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.22), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .padding(10)
                        .help("Return to native multi-agent view  ⌘⌥C")
                    }
                }
        }
    }
}

/// Typing into another Mac's session shows here at once; its own screen takes seconds to come back with it.
private struct RemoteNote: View {
    @ObservedObject var tab: TabModel
    let paper: Color
    var body: some View {
        if let n = tab.remoteNote {
            Text(n).font(mono(11)).lineLimit(2).padding(.horizontal, 10).padding(.vertical, 6)
                .background(paper).overlay(Rectangle().stroke(Color.primary.opacity(0.35), lineWidth: 1))
                .padding(8).allowsHitTesting(false)
        }
    }
}

// ─── Terminal host: shows the active tab's NSView ───

struct TerminalPane: NSViewRepresentable {
    @ObservedObject var controller: KnifeWindowController

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ container: NSView, context: Context) {
        guard let tab = controller.activeTab else {
            container.subviews.forEach { $0.removeFromSuperview() }
            return
        }
        let tv = tab.view
        if tv.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            tv.frame = container.bounds
            tv.autoresizingMask = [.width, .height]
            container.addSubview(tv)
        }
        DispatchQueue.main.async {
            if let w = tv.window, w.firstResponder !== tv, w.isKeyWindow {
                w.makeFirstResponder(tv)
            }
        }
    }
}

// ─── Sidebar ───

struct SidebarView: View, SidebarType {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var theme = AppModel.shared.theme
    @State private var projects: [Project] = []
    @State private var meta = Projects.SidebarMeta()
    @State private var sectioned: [(ProjectSection, [Project])] = []
    @State private var elsewhere: [Project] = []   // in the manifest, checked out only on another Mac
    @State private var query = ""
    @State private var drag: SidebarDrag?
    @State private var hoverSection: ProjectSection?
    /// Something is flagged for review, as of the last rebuild — so the review header doesn't
    /// come or go mid-drag (dragging the last one out leaves it, empty, until the drop).
    @State private var hasReview = false
    /// The sidebar's folders. A project drag files into them as it goes (like `sectioned`) and
    /// endDrag saves what's on screen.
    @State private var tree = FolderTree()
    /// Where a dragged folder would land if let go now, or the folder a project is held over.
    @State private var folderSpot: FolderSpot?
    @State private var naming: FolderNaming?
    @State private var folderNameText = ""
    @AppStorage("knife.collapsedSections") private var collapsedRaw = ""
    @AppStorage("knife.collapsedFolders") private var collapsedFoldersRaw = ""
    @AppStorage("knife.expandedProjects") private var expandedRaw = ""   // see ExpandedProjects
    /// project path → its recent chats, for expanded projects only. Read off the main thread, never in body.
    @State private var chats: [String: [RecentChat]] = [:]
    @AppStorage(NewTabs.key) private var newTabStart = ""   // redraws on a change; read through NewTabs
    @State private var renaming: Project?
    @State private var renameText = ""
    @State private var renamingTab: TabModel?
    @State private var tabNameText = ""
    @State private var tabContextText = ""
    @AppStorage(TabGroups.foldsKey) private var foldedTabGroupsRaw = ""   // TabSection ids and TabTier fold keys, one per line
    @AppStorage(Watcher.key) private var nameWatches = false
    @State private var dropGroup: String?       // the TabSection.id a dragged tab would land in if let go now
    @State private var tabFolderNaming: TabFolderNaming?
    @State private var tabFolderText = ""
    @State private var closingFolder: TabFolder?
    @State private var hoverTabGroup: String?   // the repo header (TabSection.id) under the pointer, for its "+"
    @State private var activeRepo: RepoKey?   // the active tab's, for its prompt section
    @State private var pointerInside = false
    @State private var projectsNumber = 0   // the zach style's "06 · PROJECTS": after PromptSections' (NextSectionNumber)
    @AppStorage("tasksView") private var tasksView = false
    @ObservedObject private var chief = ChiefClient.shared.badge
    @FocusState private var searchFocused: Bool

    var body: some View {
        let _ = Perf.sidebarBody()
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 38) // room for traffic lights
            if theme.user.dotKey { ZachDotKey() }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    // Your folders, then the other tabs as active / dormant, repo groups under each
                    // (see TabGroups): under active, groups with a tab that needs you first, then done,
                    // then working, then the rest, most recent first; manual order kept within a group. Header clicks
                    // fold. While nothing is active the tier header isn't drawn, so a window of
                    // plain shells reads as a plain list of repo groups.
                    VStack(alignment: .leading, spacing: 1) {
                        let byId = Dictionary(controller.tabs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                        let folded = TabGroups.folded(foldedTabGroupsRaw)
                        let tierHeaders = TabGroups.showsTierHeaders(controller.tabTiers)
                        let indent = tierHeaders ? Self.indent(1) : 0
                        ForEach(controller.tabTiers, id: \.tier) { tier in
                            let tierShut = tierHeaders && folded.contains(tier.tier.foldKey)
                            if tierHeaders {
                                if theme.user.numberedLabels {
                                    zachTierHeader(tier, folded: tierShut,
                                                   number: (controller.tabTiers.firstIndex { $0.tier == tier.tier } ?? 0) + 1,
                                                   tabs: tier.repos.flatMap(\.ids).compactMap { byId[$0] })
                                } else {
                                    tabTierHeader(tier, folded: tierShut, tabs: tier.repos.flatMap(\.ids).compactMap { byId[$0] })
                                }
                            }
                            if !tierShut {
                                ForEach(tier.repos, id: \.id) { section in
                                    let shut = folded.contains(section.id)
                                    VStack(alignment: .leading, spacing: 1) { // one block, so the project's color has no gaps
                                        groupHeader(section, folded: shut, indent: indent,
                                                    underTier: tierHeaders && section.id == tier.repos.first?.id,
                                                    tabs: section.ids.compactMap { byId[$0] })
                                        if !shut {
                                            let quiet = section.quiet, showQuiet = folded.contains(section.quietKey)
                                            ForEach(section.ids.filter { !quiet.contains($0) }.compactMap { byId[$0] }) { tab in
                                                tabRow(tab, in: section, indent: indent, dormant: tier.tier == .dormant)
                                            }
                                            if !quiet.isEmpty {
                                                let old = section.ids.filter(quiet.contains).compactMap { byId[$0] }
                                                quietLine(section, shown: showQuiet, tabs: old, indent: indent)
                                                if showQuiet { ForEach(old) { tab in tabRow(tab, in: section, indent: indent, dormant: true) } }
                                            }
                                        }
                                    }
                                    .background(Typography.shared.projectWash(section.group.key))
                                    // where a dragged tab would land: drawn over the group, so nothing reflows mid-drag
                                    .background(dropGroup == section.id ? theme.accentColor.opacity(0.15) : Color.clear)
                                }
                            }
                        }
                    }
                    // While the pointer is over the tabs, no tab changes tier or group and no
                    // group moves: rows never move under a click, and a press isn't turned into a
                    // drag by a row sliding away. Dots and status words keep updating live.
                    .onHover { inside in
                        if inside {
                            controller.freezeTabGroups(true)
                        } else {
                            for t in controller.tabs { t.refreshRepoGroup() } // a cd, while the list held still
                            withAnimation(.easeInOut(duration: 0.2)) { controller.freezeTabGroups(false) }
                        }
                    }
                    // a click starts what Settings says, or asks when that says so; shift-click is a plain shell
                    Button(action: {
                        guard NewTabs.start == .ask, !NSEvent.modifierFlags.contains(.shift) else {
                            controller.newTab(NSEvent.modifierFlags.contains(.shift) ? nil : NewTabs.agent); return
                        }
                        PointerMenu.show([("New Claude Tab", { controller.newTab(.claude) }),
                                          ("New agy Tab", { controller.newTab(.agy) })]
                                         + (AgyNYC.available ? [("New agy Tab in NYC", { controller.newAgyNYCTab() })] : [])
                                         + [("New Codex Tab", { controller.newTab(.codex) }),
                                            ("New Plain Shell", { controller.newTab(nil) })])
                    }) {
                        HStack(spacing: 6) {
                            Text("+").font(ui(12))
                            Text("new tab").font(ui(theme.user.chromeSizes ? 12.5 : 11))
                        }
                        .foregroundStyle(labelInk(theme.muted))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .help(NewTabs.start == .ask ? "new tab: click to choose claude, agy, codex or a plain shell\nclaude ⌘T · agy ⌃⌘T · codex ⌃⇧⌘T · plain shell ⌥⌘T or shift-click"
                          : "new \(NewTabs.start.rawValue) tab  ⌘T — right-click for another agent or model\nagy ⌃⌘T · codex ⌃⇧⌘T · plain shell ⌥⌘T or shift-click · change it in Settings ⌘,")
                    .contextMenu {
                        NewTabMenu(nyc: AgyNYC.available ? { controller.newAgyNYCTab() } : nil) { agent, model, account in
                            controller.newTab(agent, claudeAccount: account, model: model)
                        }
                    }

                    // pick the agent for a new tab: one CLI, or several debating until they agree
                    Menu {
                        AgentMenuItems(dir: { controller.activeTab?.currentCwd ?? controller.activeTab?.opts.cwd ?? NSHomeDirectory() })
                    } label: {
                        HStack(spacing: 6) {
                            Text("+").font(ui(12))
                            Text("new agent ▾").font(ui(11))
                        }
                        .foregroundStyle(labelInk(theme.muted))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize() // .borderlessButton draws only the "+"

                    PromptSections(controller: controller, repo: activeRepo, firstNumber: theme.user.numberedLabels
                                   ? (TabGroups.showsTierHeaders(controller.tabTiers) ? controller.tabTiers.count : 0) + 1 : nil)
                        .onPreferenceChange(NextSectionNumber.self) { projectsNumber = $0 }

                    if !theme.user.sectionRules { // the zach style's sections carry their own rules
                        Rectangle().fill(Typography.shared.sidebarLine).frame(height: 1)
                            .padding(.vertical, 6)
                    }
                    if theme.user.numberedLabels {
                        // before PromptSections' first report: its count without the clipboard
                        let first = (TabGroups.showsTierHeaders(controller.tabTiers) ? controller.tabTiers.count : 0) + 1
                        ZachLabel(number: projectsNumber > 0 ? projectsNumber : first + 1 + (activeRepo != nil ? 1 : 0),
                                  title: "projects", top: 12)
                    }

                    NewProjectButton()

                    TextField("⌘K search sessions, projects", text: $query)
                        .textFieldStyle(.plain)
                        .font(ui(theme.user.chromeSizes ? 12 : 11))
                        .focused($searchFocused)
                        .padding(.horizontal, 10).padding(.bottom, 4)
                        .onSubmit { // an open session that matches wins over opening the project again
                            if !query.trimmingCharacters(in: .whitespaces).isEmpty, let tab = matchedTabs.first {
                                controller.activate(tab.id); controller.showBoard = false; controller.showChief = false; tasksView = false
                                query = ""; searchFocused = false
                            } else if let first = query.trimmingCharacters(in: .whitespaces).isEmpty
                                ? projects.first : filtered.first {
                                open(project: first)
                            }
                        }
                        .onExitCommand { query = ""; searchFocused = false }

                    if query.trimmingCharacters(in: .whitespaces).isEmpty {
                        // Headers are always rendered: revealing them only while dragging
                        // reflowed the whole list the instant a row was picked up, so the
                        // row under the cursor was no longer the one you grabbed.
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(ProjectSection.allCases.filter { $0 != .review || hasReview }, id: \.self) { section in
                                let rows = projects(in: section)
                                let byPath = Dictionary(rows.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
                                sectionHeader(section)
                                    .onDrop(of: [.text], delegate: ProjectSectionDrop(
                                        target: section, drag: $drag,
                                        hoverSection: $hoverSection, folderSpot: $folderSpot,
                                        canMove: tree.canMove(_:to:),
                                        liveMove: liveMove(_:into:),
                                        end: endDrag))
                                if !isCollapsed(section) {
                                    ForEach(tree.lines(in: section, paths: rows.map(\.path), collapsed: isFolderCollapsed)) { line in
                                        switch line {
                                        case .folder(let f, let depth, let count):
                                            folderHeader(f, depth: depth, count: count)
                                        case .project(let path, let depth):
                                            if let p = byPath[path] { sectionRow(p, in: section, depth: depth) }
                                        }
                                    }
                                }
                            }
                        }
                        // the list's own right-click (rows and headers have theirs): folders from disk
                        .contentShape(Rectangle())
                        .contextMenu { rootsMenu }
                    } else {
                        if !matchedTabs.isEmpty {
                            Text("open sessions").font(ui(9)).foregroundStyle(detailInk())
                                .padding(.horizontal, 10).padding(.top, 4)
                            ForEach(matchedTabs) { tab in
                                tabRow(tab, in: nil, indent: 0, dormant: false)
                                    .background(Typography.shared.projectWash(tab.repoGroup.key))
                            }
                        }
                        ForEach(filtered) { p in projectRow(p).background(Typography.shared.projectWash(Typography.iconKey(p.path))) }
                    }
                    // manifest projects that only exist on another Mac — open = clone here
                    ForEach(filteredElsewhere) { p in
                        Button(action: { AppModel.shared.openProject(p.path, cmd: (NewTabs.agent ?? .claude).rawValue); query = ""; searchFocused = false }) {
                            HStack(spacing: 6) {
                                if theme.user.emoticons {
                                    FolderSymbol(emoji: Emoji.forPath(p.path), path: p.path, name: p.name)
                                }
                                Text(p.name).font(ui(11)).lineLimit(1)
                                Spacer(minLength: 0)
                                Text("clone").font(ui(9))
                            }
                            .foregroundStyle(labelInk(theme.muted))
                            .padding(.horizontal, 10).padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("on another Mac — opens by cloning it here")
                        .contextMenu { projectMenu(p, local: false) }
                    }

                    JobBox()
                }
                .padding(.vertical, 4)
            }
            .onHover { inside in
                pointerInside = inside
                if !inside { refreshChats() } // what was held while the pointer was here catches up
            }

        }
        .modifier(SidebarInk())
        .onDrop(of: [.text], isTargeted: nil) { _ in
            endDrag()
            return true
        }
        .onAppear { rebuild(); refreshRepo() }
        .onChange(of: controller.activeId) { old, new in
            refreshRepo()
            // ⌘1–9, a notification, the board…: the tab asked for shows, even in a folded group
            let raw = TabGroups.revealing(active: new, previous: old, in: controller.tabTiers, folded: foldedTabGroupsRaw)
            if raw != foldedTabGroupsRaw { foldedTabGroupsRaw = raw }
        }
        .alert(naming?.title ?? "", isPresented: Binding(
            get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("name", text: $folderNameText)
            Button("save") { commitFolderName() }
            Button("cancel", role: .cancel) { naming = nil }
        } message: {
            Text("a folder in the sidebar only — nothing on disk changes")
        }
        .alert(tabFolderNaming?.title ?? "", isPresented: Binding(
            get: { tabFolderNaming != nil }, set: { if !$0 { tabFolderNaming = nil } })) {
            TextField("name", text: $tabFolderText)
            Button("save") { commitTabFolderName() }
            Button("cancel", role: .cancel) { tabFolderNaming = nil }
        } message: {
            Text("a folder of tabs in the sidebar only — nothing on disk changes")
        }
        .alert("close every tab in “\(closingFolder?.name ?? "")”?", isPresented: Binding(
            get: { closingFolder != nil }, set: { if !$0 { closingFolder = nil } }), presenting: closingFolder) { f in
            Button("close tabs", role: .destructive) { controller.closeFolder(f.id) }
            Button("cancel", role: .cancel) {}
        } message: { f in
            Text(closingNote(f))
        }
        // A hover exit never arrives if you leave the app with the pointer parked on
        // the tabs; don't leave the list frozen until the mouse moves again.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { n in
            guard (n.object as? NSWindow) === controller.window else { return }
            controller.freezeTabGroups(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { n in
            guard (n.object as? NSWindow) === controller.window else { return }
            rebuildIfIdle()
            refreshRepo()
        }
        .onReceive(Timer.publish(every: 10, on: .main, in: .common).autoconnect()) { _ in // manifest syncs every ~10s
            rebuildIfIdle()
            // a cd into or out of a repo shows up here; not while the pointer is over the sidebar,
            // where the repo section appearing would slide every row below it under the pointer
            if !pointerInside { refreshRepo() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .knifeFocusSearch)) { _ in
            if controller.window?.isKeyWindow ?? false { searchFocused = true }
        }
        .alert("rename tab", isPresented: Binding(
            get: { renamingTab != nil }, set: { if !$0 { renamingTab = nil } })) {
            TextField("name", text: $tabNameText)
            TextField("context", text: $tabContextText, prompt: Text("context — Claude fills this in as it works"))
            Button("save") { commitTabRename() }
            Button("cancel", role: .cancel) { renamingTab = nil }
        } message: {
            Text(renamingTab?.opts.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "")
        }
        .alert("rename project", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("name", text: $renameText)
            Button("save") { commitRename() }
            Button("cancel", role: .cancel) { renaming = nil }
        } message: {
            Text(renaming.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "")
        }
    }

    /// Right-click a project that only exists on another Mac: its repo's web page (from the
    /// manifest's remote). Local rows get the same links inside ProjectRow's own menu.
    @ViewBuilder
    private func projectMenu(_ p: Project, local: Bool) -> some View {
        ProjectRow.links(p, local: local)
    }

    private var matchedTabs: [TabModel] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        return controller.sidebarOrder.filter {
            $0.displayTitle.lowercased().contains(q)
                || (($0.opts.cwd ?? "") as NSString).lastPathComponent.lowercased().contains(q)
        }
    }

    private var filtered: [Project] { filter(projects) }
    private var filteredElsewhere: [Project] { filter(elsewhere) }

    private func filter(_ list: [Project]) -> [Project] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return list }
        return list.filter { $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q) }
    }

    /// `section`: the group it's drawn in, nil in search results. In a folder the label still leaves out the
    /// project's own name, as it does under the project's header; the tooltip has it.
    private func tabRow(_ tab: TabModel, in section: TabSection?, indent: CGFloat, dormant: Bool) -> some View {
        let groupName = section == nil ? "" : section?.tier == .filed ? tab.repoGroup.name : section?.group.name ?? ""
        let activateTab = {
            controller.activate(tab.id)
            if tasksView { tasksView = false }
            if controller.showChief { controller.showChief = false }
            if !query.isEmpty { controller.showBoard = false; query = ""; searchFocused = false }
        }
        return Group {
            if theme.user.rightTitles {
                ZachTabRow(tab: tab, active: tab.id == controller.activeId, groupName: groupName, dormant: dormant,
                           activate: activateTab,
                           close: { controller.closeTab(tab.id) },
                           rename: { startTabRename(tab) })
            } else {
                TabRow(tab: tab, active: tab.id == controller.activeId, groupName: groupName, indent: indent,
                       activate: activateTab,
                       close: { controller.closeTab(tab.id) },
                       rename: { startTabRename(tab) })
            }
        }
            .opacity(drag == .tab(tab.id) ? 0.4 : section?.quiet.contains(tab.id) == true ? 0.6 : 1.0)
            .onDrag {
                let id = tab.id
                // Deferred: writing state inside onDrag re-renders the row while
                // AppKit is opening the drag session, which cancels it.
                DispatchQueue.main.async { drag = .tab(id) }
                return NSItemProvider(object: String(id) as NSString)
            }
            .onDrop(of: [.text], delegate: TabReorderDrop(
                targetId: tab.id, drag: $drag, controller: controller,
                sameGroup: sameShownGroup, over: { on in hoverDrop(section, on) }, end: { dropTab(on: section) }))
            .contextMenu {
                Button("Rename…") { startTabRename(tab) } // this row's tab, as a double-click does
                if !tab.isWatcher { folderMenu(tab) }
                MarkDoneItem(tab: tab)
                ProjectColorMenu(key: tab.repoGroup.key, name: tab.repoGroup.name)
                if theme.user.emoticons { IconColorMenu(path: tab.opts.cwd, name: tab.title) }
                if theme.user.rightTitles { WorkStatusMenu(tab: tab) } // the style that shows the word
                if tab.opts.guest == nil {
                    AgentMenu(dir: { tab.currentCwd ?? tab.opts.cwd })
                    if let f = tab.fork { Button("Fork Session to a New Tab") { controller.addTab(f) } }
                    Button("Invite to Session…") { Collab.shared.invite(tab) }
                } else {
                    Button(tab.opts.machine.map { "Close on \($0)" } ?? "Leave Session") { controller.closeTab(tab.id) }
                }
            }
    }

    /// Whether two tabs are drawn in the same repo group under the same tier (frozen while the
    /// pointer is over the tab list, live otherwise), or in the same part of a folder. Drags compare
    /// this, so they match what's on screen.
    private func sameShownGroup(_ a: Int, _ b: Int) -> Bool {
        controller.tabSections.contains { $0.ids.contains(a) && $0.ids.contains(b) && $0.quiet.contains(a) == $0.quiet.contains(b) }
    }

    // ─── Folders of tabs ───

    @ViewBuilder
    private func folderMenu(_ tab: TabModel) -> some View {
        let here = TabFolders.list[tab.opts.folder]?.id
        Menu("Move to Folder") {
            ForEach(TabFolders.list.folders.filter { $0.id != here }, id: \.id) { f in
                Button(f.name) { controller.file([tab.id], into: f.id) }
            }
            if TabFolders.list.folders.contains(where: { $0.id != here }) { Divider() }
            Button("New Folder…") { tabFolderText = ""; tabFolderNaming = .new(tab.id) }
        }
        if here != nil { Button("Take Out of Folder") { controller.file([tab.id], into: nil) } }
    }

    private func commitTabFolderName() {
        switch tabFolderNaming {
        case .new(let id): controller.file([id], intoFolderNamed: tabFolderText)
        case .rename(let f): controller.renameFolder(f.id, to: tabFolderText)
        case nil: break
        }
        tabFolderNaming = nil
    }

    private func closingNote(_ f: TabFolder) -> String {
        let tabs = controller.tabs.filter { $0.opts.folder == f.id }
        let working = tabs.filter(\.working).count, needs = tabs.filter { $0.urgency == .needsYou }.count
        return [tabs.count == 1 ? "1 tab" : "\(tabs.count) tabs",
                working > 0 ? "\(working) still working" : nil, needs > 0 ? TabUrgency.summary(tabs.map(\.urgency)) : nil]
            .compactMap { $0 }.joined(separator: ", ") + ". Claude chats stay under “resume chat” in their project’s right-click."
    }

    /// Whether the dragged tab would change place by being dropped on `section`: into a folder it isn't in, or
    /// out of its folder onto any project's group. Which project it's under isn't yours to drag.
    private func takes(_ section: TabSection?) -> Bool {
        guard case .tab(let id) = drag, let section, let tab = controller.tabs.first(where: { $0.id == id }), !tab.isWatcher else { return false }
        let now = TabFolders.list[tab.opts.folder]?.id, there = TabFolder.id(of: section.group)
        return now != there
    }

    private func hoverDrop(_ section: TabSection?, _ on: Bool) {
        guard let id = section?.id else { return }
        if on, takes(section) { dropGroup = id } else if dropGroup == id { dropGroup = nil }
    }

    /// Every drop on the tab list ends here: what it changes, then the end of any drag.
    private func dropTab(on section: TabSection?) {
        if case .tab(let id) = drag, let section, takes(section) { controller.file([id], into: TabFolder.id(of: section.group)) }
        dropGroup = nil
        endDrag()
    }

    /// The line a folder's dormant tabs are behind: "▸ 3 quiet", and how many of them need you.
    private func quietLine(_ section: TabSection, shown: Bool, tabs: [TabModel], indent: CGFloat) -> some View {
        HStack(spacing: 4) {
            Text(shown ? "▾" : "▸")
            Text("\(tabs.count) quiet")
            Spacer(minLength: 0)
            if !shown { foldedStatus(tabs) }
        }
        .font(ui(10)).foregroundStyle(detailInk())
        .padding(.leading, 22 + indent).padding(.trailing, 10).padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { foldedTabGroupsRaw = TabGroups.toggledFold(section.quietKey, in: foldedTabGroupsRaw) }
        .onDrop(of: [.text], delegate: TabGroupDrop(drag: $drag, over: { hoverDrop(section, $0) }, end: { dropTab(on: section) }))
        .help("tabs in this folder you haven’t used for a day")
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
    }

    /// "active 10" / "dormant 5", the status groups' header from before repo grouping.
    private func tabTierHeader(_ tier: TabTierSection, folded: Bool, tabs: [TabModel]) -> some View {
        HStack(spacing: 4) {
            Text(tier.tier.label)
                .foregroundStyle(Typography.shared.sidebarSecondary)
            Text(folded ? "▸ \(tier.count)" : "\(tier.count)").foregroundStyle(detailInk())
            Spacer(minLength: 0)
            if folded { foldedStatus(tabs) }
        }
        .font(ui(10))
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
        .onTapGesture { foldedTabGroupsRaw = TabGroups.toggledFold(tier.tier.foldKey, in: foldedTabGroupsRaw) }
        .contextMenu { foldAllMenu }
    }

    /// The zach style's tier header, "01 · ACTIVE 7"; folded, "01 ▸ ACTIVE 7".
    private func zachTierHeader(_ tier: TabTierSection, folded: Bool, number: Int, tabs: [TabModel]) -> some View {
        ZachLabel(number: number, folded: folded ? true : nil, title: tier.tier.label, count: "\(tier.count)") {
            zachFoldedDot(folded: folded, tabs: tabs, dormant: tier.tier == .dormant)
        }
        .onTapGesture { foldedTabGroupsRaw = TabGroups.toggledFold(tier.tier.foldKey, in: foldedTabGroupsRaw) }
        .contextMenu { foldAllMenu }
    }

    /// A folded zach header's status: with zachDots its loudest tab's dot in the rows' dot column
    /// (laid out folded or not, so folding moves nothing); otherwise the house dot and word.
    @ViewBuilder
    private func zachFoldedDot(folded: Bool, tabs: [TabModel], dormant: Bool) -> some View {
        if theme.user.zachDots {
            ZachDotColumn { if folded { ZachHeaderDot(tabs: tabs, dormant: dormant) } }
        } else if folded {
            foldedStatus(tabs)
        }
    }

    /// A tier or repo header's right-click; the same items are in the View menu.
    @ViewBuilder
    private var foldAllMenu: some View {
        OrganizeMenuItems(controller: controller)
        Divider()
        TabGroupSortMenu()
        Divider()
        Button("Fold All Groups") { controller.foldAllTabGroups() }
        Button("Unfold All Groups") { controller.unfoldAllTabGroups() }
    }

    /// A folded header still says what the tabs inside want: "2 need you" in the rows' orange, else "3 done",
    /// else just the working dot.
    @ViewBuilder
    private func foldedStatus(_ tabs: [TabModel]) -> some View {
        let all = tabs.map(\.urgency), words = TabUrgency.summary(all)
        if let top = all.min(), top != .none {
            Circle().fill(top.color(theme)).frame(width: 6, height: 6)
            if !words.isEmpty {
                Text(words).font(ui(9)).fixedSize()
                    .foregroundStyle(top == .needsYou ? AnyShapeStyle(theme.attentionColor) : AnyShapeStyle(Typography.shared.sidebarSecondary))
            }
        }
    }

    /// The repo's row, one step in under its tier's header: a click opens its Chief, or its watcher when Settings
    /// says so (a dormant repo has nothing to watch: it folds); the chevron folds it.
    private func groupHeader(_ section: TabSection, folded: Bool, indent: CGFloat, underTier: Bool, tabs: [TabModel]) -> some View {
        let folder = TabFolders.list[TabFolder.id(of: section.group)]
        let user = theme.user, hovered = hoverTabGroup == section.id, hasChief = section.group != .shell && section.tier != .filed
        let note = hasChief ? chief.notes[section.group.key] : nil
        let fold = { foldedTabGroupsRaw = TabGroups.toggledFold(section.id, in: foldedTabGroupsRaw) }
        let watch = { Watcher.open(section.group, dir: root(of: section), in: controller) }
        let open: (() -> Void)? = !hasChief ? nil
            : !nameWatches ? { controller.openChief(projectKey: section.group.key) }
            : section.tier == .active ? watch : nil
        return FolderRow(
            name: section.group.name, emoji: user.rightTitles && user.emoticons ? tabs.first?.emoji : nil,
            path: tabs.first?.opts.cwd,
            count: section.ids.count, folded: folded, hovered: hovered,
            open: open, watches: nameWatches,
            selected: hasChief && controller.showChief && controller.chiefProjectKey == section.group.key,
            note: note, indent: indent, underTier: underTier, fold: fold
        ) {
            zachFoldedDot(folded: folded, tabs: tabs, dormant: section.tier == .dormant)
        } plus: { // past the dot column too (16 pt + the stack's 6) where it follows the "+"
            groupPlusTarget(section, hovered: hovered, inset: user.rightTitles ? 34 : user.sectionRules ? 12 : 10, reach: note == nil ? 28 : 11)
        }
        .onHover { inside in
            if inside { hoverTabGroup = section.id } else if hoverTabGroup == section.id { hoverTabGroup = nil }
        }
        .onDrop(of: [.text], delegate: TabGroupDrop(drag: $drag, over: { hoverDrop(section, $0) }, end: { dropTab(on: section) }))
        .contextMenu {
            Button(folded ? "Unfold" : "Fold", action: fold)
            if let open { Button(nameWatches ? "Watch with Claude" : "Open Chief", action: open) }
            ProjectColorMenu(key: section.group.key, name: section.group.name, title: folder == nil ? "Project Color" : "Folder Color")
            if let folder {
                Button("Rename Folder…") { tabFolderText = folder.name; tabFolderNaming = .rename(folder) }
                if TabFolders.list.canMove(folder.id, by: -1) { Button("Move Folder Up") { controller.moveFolder(folder.id, by: -1) } }
                if TabFolders.list.canMove(folder.id, by: 1) { Button("Move Folder Down") { controller.moveFolder(folder.id, by: 1) } }
                Button("Ungroup") { controller.ungroupFolder(folder.id) }
                Button("Close All Tabs…") { closingFolder = folder }
            }
            Divider()
            Menu("New Session") { groupSessionMenu(section) }
            Divider()
            foldAllMenu
        }
    }

    /// What a click on a group's "+" hits: the header's trailing end at its full height, reaching 20 pt left of
    /// the 8 pt glyph, so a click that lands beside the "+" starts a session and doesn't fold the group.
    /// `inset`: from the header's trailing edge to the glyph's. `reach`: from there to its left end, less where
    /// Chief's words stand.
    private func groupPlusTarget(_ section: TabSection, hovered: Bool, inset: CGFloat, reach: CGFloat) -> some View {
        Button {   // a click starts what Settings says, or chooses when that says to ask; ⌥-click is agy at once
            if NSEvent.modifierFlags.contains(.option) { newSession(in: section, agent: .agy); return }
            if !NewTabs.projectAsks { newSession(in: section, agent: NewTabs.agent); return }
            PointerMenu.show([("New Claude Session", { newSession(in: section, agent: .claude) }),
                              ("New agy Session", { newSession(in: section, agent: .agy) })]
                             + (nycProject(in: section).map { p in [("New agy Session in NYC", { newNYCSession(in: section, project: p) })] } ?? [])
                             + [("New Codex Session", { newSession(in: section, agent: .codex) })])
        } label: {
            Color.clear.frame(width: inset + reach).frame(maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("new session in \(section.group.name): click " + (NewTabs.projectAsks ? "to choose claude, agy or codex" : "for \(NewTabs.start.rawValue), right-click for another agent or model") + "\n⌥-click for agy")
        .contextMenu { groupSessionMenu(section) }
        .allowsHitTesting(hovered)
    }

    private func groupSessionMenu(_ section: TabSection) -> some View {
        NewTabMenu(nyc: nycProject(in: section).map { p in { newNYCSession(in: section, project: p) } }) { agent, model, account in
            newSession(in: section, agent: agent, claudeAccount: account, model: model)
        }
    }

    /// A group's "+" or right-click: a fresh claude, agy or codex (nil: a plain shell) at the root of the repo (or in the folder, for
    /// a group that isn't one). A repo group can span clones, so it's the root of its most recently used tab's.
    private func newSession(in section: TabSection, agent: Agent?, claudeAccount: String? = nil, model: AgentModelFamily? = nil) {
        let dir = root(of: section)
        if let dir { Projects.touch(dir) }
        let cmd = agent?.launchCommand(claudeAccount: claudeAccount, model: model)
        let res = agent == .claude ? ClaudeAccounts.shared.restoreCommand(account: claudeAccount) : agent?.restoreCommand
        let folder = TabFolder.id(of: section.group) // started in a folder, it's listed there, under its project's name
        controller.addTab(TabOptions(cwd: dir, cmd: cmd,
                                     title: section.group.key == "shell" ? nil : folder == nil ? section.group.name : TabGroupID.of(cwd: dir).name,
                                     restoreCmd: res, lastActivity: Date(), folder: folder, placed: folder != nil))
    }

    private func root(of section: TabSection) -> String? {
        let recent = controller.tabs.filter { section.ids.contains($0.id) }
            .max { ($0.lastActivity ?? .distantPast) < ($1.lastActivity ?? .distantPast) }
        return (recent?.currentCwd ?? recent?.opts.cwd).map { Repos.locate($0)?.root ?? $0 }
    }

    /// The group's project as the HQ mini has it; nil (no menu item) for a group outside ~/Code/active.
    private func nycProject(in section: TabSection) -> String? {
        guard AgyNYC.available else { return nil }
        return controller.tabs.lazy.filter { section.ids.contains($0.id) }.compactMap { AgyNYC.project(of: $0.opts.cwd) }.first
    }

    private func newNYCSession(in section: TabSection, project: String) {
        let cmd = AgyNYC.launch(project: project), folder = TabFolder.id(of: section.group)
        controller.addTab(TabOptions(cwd: NSHomeDirectory() + "/Code/active/" + project, cmd: cmd,
                                     title: "\(folder == nil ? section.group.name : project) · NYC", restoreCmd: cmd, lastActivity: Date(),
                                     folder: folder, placed: folder != nil))
    }

    private func projects(in section: ProjectSection) -> [Project] {
        sectioned.first { $0.0 == section }?.1 ?? []
    }

    /// `expand`: the row's disclosure; nil leaves it off (search results).
    private func projectRow(_ p: Project, depth: Int = 0, expand: (() -> Void)? = nil) -> some View {
        ProjectRow(project: p, starred: meta.byPath[p.path]?.starred ?? false,
                   flagged: meta.byPath[p.path]?.flagged,
                   indent: Self.indent(depth),
                   folder: meta.tree?.place[p.path].flatMap { meta.tree?.folder($0)?.name },
                   expanded: expand != nil && isExpanded(p.path),
                   toggleExpand: expand,
                   open: { open(project: p) },
                   openChat: { open(project: p, cmd: $0) },
                   toggleStar: { toggleStar(p) },
                   toggleFlag: { toggleFlag(p) },
                   move: { move(p, to: $0) },
                   rename: { renameText = p.name; renaming = p },
                   unfile: { saveTree { $0.file(p.path, into: nil) } })
    }

    /// A project in its section (or one of the section's folders), draggable, with its recent
    /// chats under it when expanded. One unit in the list, so the chats travel with a dragged
    /// project; only the project row itself is a drag source and a place to drop beside.
    private func sectionRow(_ p: Project, in section: ProjectSection, depth: Int) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            projectRow(p, depth: depth, expand: { toggleExpanded(p.path) })
                .onDrag {
                    let path = p.path
                    DispatchQueue.main.async { drag = .project(path) }
                    return NSItemProvider(object: "proj:\(path)" as NSString)
                }
                .onDrop(of: [.text], delegate: ProjectRowDrop(
                    targetPath: p.path, targetSection: section,
                    drag: $drag,
                    liveMove: liveMove(_:before:in:),
                    end: endDrag))
            if isExpanded(p.path) { chatRows(p, depth: depth + 1) }
        }
        .background(Typography.shared.projectWash(Typography.iconKey(p.path)))
        .opacity(drag == .project(p.path) || draggedFolderHolds(tree.folder(of: p.path, in: section)) ? 0.4 : 1.0)
    }

    /// An expanded project's recent chats. Nothing until the first read lands — better than a
    /// "no chats yet" that flips to a list. A drop here only ends the drag, like anywhere else.
    @ViewBuilder
    private func chatRows(_ p: Project, depth: Int) -> some View {
        if let list = chats[p.path] {
            VStack(alignment: .leading, spacing: 1) {
                if list.isEmpty {
                    Text("no chats yet").font(ui(11)).foregroundStyle(detailInk())
                        .padding(.leading, 10 + Self.indent(depth)).padding(.trailing, 10).padding(.vertical, 3)
                }
                ForEach(list) { c in
                    ChatRow(chat: c, isOpen: AppModel.shared.tab(session: c.id) != nil, indent: Self.indent(depth),
                            resume: { ProjectChatsMenu.resume(c.id, filesDir: c.accountFilesDir) { open(project: p, cmd: $0) } })
                }
            }
            .contentShape(Rectangle())
            .onDrop(of: [.text], delegate: EndDragDrop(drag: $drag, end: endDrag))
        }
    }

    static let chatLimit = 8

    private func isExpanded(_ path: String) -> Bool { ExpandedProjects.parse(expandedRaw).contains(path) }

    private func toggleExpanded(_ path: String) {
        let opening = !isExpanded(path)
        expandedRaw = ExpandedProjects.toggled(path, in: expandedRaw)
        if opening { loadChats([path]) } else { chats[path] = nil }
    }

    /// No pointer on the sidebar and no drag: rows below may change.
    private var sidebarIdle: Bool { !pointerInside && drag == nil }

    /// Re-reads the expanded projects' chats. While the pointer is on the sidebar only the ones
    /// with nothing loaded yet are read: rows never appear, vanish or reorder under it.
    private func refreshChats() {
        loadChats(ExpandedProjects.toLoad(expanded: ExpandedProjects.parse(expandedRaw), listed: projects.map(\.path),
                                          loaded: Set(chats.keys), idle: sidebarIdle))
    }

    /// Lists and titles the chats off the main thread. A result that lands once the pointer is on
    /// the sidebar only fills a project that had nothing; the rest wait for the next idle refresh.
    private func loadChats(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        let limit = Self.chatLimit
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                paths.map { ($0, RecentChats.list(cwd: $0, limit: limit)) }
            }.value
            for (path, list) in loaded where isExpanded(path) && (sidebarIdle || chats[path] == nil) {
                if chats[path] != list { chats[path] = list }
            }
        }
    }

    private static func indent(_ depth: Int) -> CGFloat { CGFloat(depth) * 12 }
    /// Fixed so a folder dragged over one can tell its top, middle and bottom apart.
    static var folderRowHeight: CGFloat { 21 * max(1, Typography.shared.sidebarScale) }

    private func folderHeader(_ f: SidebarFolder, depth: Int, count: Int) -> some View {
        let shut = isFolderCollapsed(f.id)
        return HStack(spacing: 6) {
            Text(shut ? "▸" : "▾").font(ui(10)).foregroundStyle(detailInk()).frame(width: 14)
            Text(f.name).font(ui(theme.user.chromeSizes ? 12 : 11)).foregroundStyle(labelInk()).lineLimit(1)
            if shut { Text("\(count)").font(ui(10)).foregroundStyle(detailInk()) }
            Spacer(minLength: 0)
        }
        .padding(.leading, 10 + Self.indent(depth)).padding(.trailing, 10)
        .frame(height: Self.folderRowHeight)
        // drop feedback draws over the row, never beside it: nothing reflows mid-drag
        .background(folderSpot == .into(f.id) ? theme.accentColor.opacity(0.15) : Color.clear)
        .overlay(alignment: .top) {
            if folderSpot == .before(f.id) { Rectangle().fill(theme.accentColor).frame(height: 2) }
        }
        .overlay(alignment: .bottom) {
            if folderSpot == .after(f.id) { Rectangle().fill(theme.accentColor).frame(height: 2) }
        }
        .opacity(draggedFolderHolds(f.id) ? 0.4 : 1.0)
        .contentShape(Rectangle())
        .onTapGesture { toggleFolder(f.id) }
        .contextMenu {
            Button("new folder") { startNaming(.new(f.section, parent: f.id)) }
            Button("rename…") { startNaming(.rename(f)) }
            Button("delete “\(f.name)”") { deleteFolder(f.id) }
        }
        .help("a sidebar folder — drag projects onto it; drag it to reorder or nest")
        .onDrag {
            let id = f.id
            DispatchQueue.main.async { drag = .folder(id) }
            return NSItemProvider(object: "folder:\(id)" as NSString)
        }
        .onDrop(of: [.text], delegate: FolderDrop(
            folder: f, open: !shut, drag: $drag, spot: $folderSpot,
            canMove: tree.canMove(_:to:),
            fileInto: liveMove(_:intoFolder:),
            end: endDrag))
    }

    /// The folder being dragged is `id` or holds it, so it dims with the rest of what's moving.
    private func draggedFolderHolds(_ id: String?) -> Bool {
        guard case .folder(let dragged) = drag, let id else { return false }
        return tree.isInside(id, dragged)
    }

    /// Adding and removing folders from disk: the project list's own right-click and each
    /// section's. Only folders added here can be removed; the built-in code roots can't.
    @ViewBuilder
    private var rootsMenu: some View {
        Button("add folder from disk…", action: addRoot)
        let roots = meta.roots ?? []
        if !roots.isEmpty { Divider() }
        ForEach(roots, id: \.self) { r in
            Button("remove “\(rootLabel(r, among: roots))” from sidebar") { removeRoot(r) }
        }
    }

    private func rootLabel(_ r: String, among roots: [String]) -> String {
        let name = (r as NSString).lastPathComponent
        let twins = roots.filter { ($0 as NSString).lastPathComponent == name }.count
        return twins > 1 ? (r as NSString).abbreviatingWithTildeInPath : name
    }

    @ViewBuilder
    private func sectionHeader(_ section: ProjectSection) -> some View {
        if theme.user.numberedLabels { zachSectionHeader(section) } else { houseSectionHeader(section) }
    }

    /// The zach style's project section headers: "★" as a heading, the rest uppercase, unnumbered.
    private func zachSectionHeader(_ section: ProjectSection) -> some View {
        let count = isCollapsed(section) ? "▸ \(projects(in: section).count)"
            : section == .review ? "\(projects(in: section).count)" : nil
        return ZachLabel(title: section == .starred ? "★" : section.rawValue, count: count,
                         top: section == .starred ? 14 : 10, heading: section == .starred)
            .background(hoverSection == section ? theme.accentColor.opacity(0.15) : Color.clear)
            .onTapGesture { toggleCollapse(section) }
            .contextMenu {
                if section != .review {
                    Button("new folder") { startNaming(.new(section, parent: nil)) }
                    Divider()
                }
                rootsMenu
            }
    }

    private func houseSectionHeader(_ section: ProjectSection) -> some View {
        HStack(spacing: 4) {
            Text(section == .starred ? "★" : section.rawValue)
                .foregroundStyle(labelInk())
            if isCollapsed(section) {
                Text("▸ \(projects(in: section).count)")
                    .foregroundStyle(detailInk())
            } else if section == .review {
                Text("\(projects(in: section).count)")
                    .foregroundStyle(detailInk())
            }
            Spacer(minLength: 0)
        }
        .font(ui(10))
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .background(hoverSection == section ? theme.accentColor.opacity(0.15) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { toggleCollapse(section) }
        .contextMenu {
            // review holds projects only while they're flagged; their folders stay in their own section
            if section != .review {
                Button("new folder") { startNaming(.new(section, parent: nil)) }
                Divider()
            }
            rootsMenu
        }
    }

    private func isFolderCollapsed(_ id: String) -> Bool {
        collapsedFoldersRaw.split(separator: ",").contains(Substring(id))
    }

    private func toggleFolder(_ id: String) { setFolder(id, collapsed: !isFolderCollapsed(id)) }

    private func setFolder(_ id: String, collapsed: Bool) {
        var set = Set(collapsedFoldersRaw.split(separator: ",").map(String.init))
        if collapsed { set.insert(id) } else { set.remove(id) }
        collapsedFoldersRaw = set.sorted().joined(separator: ",")
    }

    private func startNaming(_ n: FolderNaming) {
        if case .rename(let f) = n { folderNameText = f.name } else { folderNameText = "new folder" }
        naming = n
    }

    private func commitFolderName() {
        guard let n = naming else { return }
        naming = nil
        let name = folderNameText.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        switch n {
        case .new(let section, let parent):
            // open the way to it, so the new folder is on screen
            if isCollapsed(section) { toggleCollapse(section) }
            if let parent { setFolder(parent, collapsed: false) }
            saveTree { $0.add(name, in: section, parent: parent) }
        case .rename(let f):
            saveTree { $0.rename(f.id, to: name) }
        }
    }

    private func deleteFolder(_ id: String) {
        setFolder(id, collapsed: false) // forget its fold state with it
        saveTree { $0.delete(id) }
    }

    /// A change to the saved folders outside a drag: on the saved tree, not the live one.
    private func saveTree(_ change: (inout FolderTree) -> Void) {
        var next = Projects.loadMeta()
        var t = next.tree ?? FolderTree()
        change(&t)
        next.tree = t
        Projects.saveMeta(next)
        rebuild()
    }

    private func addRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = "Add to Sidebar"
        panel.message = "The projects inside this folder are listed in the sidebar. Nothing in it is changed."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let dir = Projects.canonRoot(url.path)
        var next = Projects.loadMeta()
        let listed = (Projects.builtInRoots + (next.roots ?? [])).map(Projects.canonRoot)
        guard !listed.contains(dir) else { NSSound.beep(); return } // already scanned
        next.roots = (next.roots ?? []) + [dir]
        Projects.saveMeta(next)
        rebuild()
    }

    /// Forgets the folder; nothing on disk is touched.
    private func removeRoot(_ root: String) {
        var next = Projects.loadMeta()
        next.roots?.removeAll { $0 == root }
        Projects.saveMeta(next)
        rebuild()
    }

    private func isCollapsed(_ section: ProjectSection) -> Bool {
        collapsedRaw.split(separator: ",").contains(Substring(section.rawValue))
    }

    private func toggleCollapse(_ section: ProjectSection) {
        var set = Set(collapsedRaw.split(separator: ",").map(String.init))
        if !set.insert(section.rawValue).inserted { set.remove(section.rawValue) }
        collapsedRaw = set.sorted().joined(separator: ",")
    }

    private func refreshRepo() {
        let next = controller.activeTab?.currentCwd.flatMap(Repos.key(for:))
        if next != activeRepo { activeRepo = next }
    }

    private func rebuild() {
        meta = Projects.loadMeta()
        let (local, remote) = Manifest.sidebarProjects()
        projects = local.map { p in
            guard let n = meta.byPath[p.path]?.name, !n.isEmpty else { return p }
            return Project(path: p.path, name: n, t: p.t)
        }
        elsewhere = remote
        sectioned = Projects.sectioned(projects, meta: meta)
        hasReview = !self.projects(in: .review).isEmpty
        tree = meta.tree ?? FolderTree()
        refreshChats()
    }

    /// The timer's and window focus's rebuild, held off mid-drag: it would reset the live order
    /// and pull the row you're holding back to where it started. A drag can't outlast the mouse
    /// button, so one still set with the button up was let go outside the window: end it the
    /// way any drop ends, keeping what's on screen.
    private func rebuildIfIdle() {
        if drag != nil {
            guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
            endDrag()
        }
        rebuild()
    }

    private func startTabRename(_ tab: TabModel) {
        tabNameText = tab.title
        tabContextText = tab.contextPinned ? (tab.context ?? "") : ""
        renamingTab = tab
    }

    /// A typed context sticks until it's cleared; cleared, the terminal's titles take over again.
    private func commitTabRename() {
        guard let tab = renamingTab else { return }
        renamingTab = nil
        let name = tabNameText.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty, name != tab.title { tab.title = name; tab.renamed = true }
        let ctx = tabContextText.trimmingCharacters(in: .whitespaces)
        if ctx.isEmpty {
            if tab.contextPinned { tab.context = nil }
            tab.contextPinned = false
        } else {
            tab.context = ctx
            tab.contextPinned = true
        }
        AppModel.shared.tabStateChanged(tab)
        AppModel.shared.saveSessionSoon()
    }

    private func commitRename() {
        guard let p = renaming else { return }
        var next = meta
        var saved = next.byPath[p.path] ?? ProjectMeta()
        let trimmed = renameText.trimmingCharacters(in: .whitespaces)
        saved.name = (trimmed.isEmpty || trimmed == (p.path as NSString).lastPathComponent) ? nil : trimmed
        next.byPath[p.path] = saved
        Projects.saveMeta(next)
        renaming = nil
        rebuild()
    }

    /// A fresh `claude`, `agy`, or `codex` restores with its own resume (`clauto`/`claude -c`, `agy -c`, `codex resume --last`); `claude -c` and `claude --resume <id>` restore as themselves.
    /// No `cmd`: a new chat with the default agent, Claude when new tabs ask or open a shell.
    private func open(project p: Project, cmd: String? = nil) {
        Projects.touch(p.path)
        let cmd = cmd ?? (NewTabs.agent ?? .claude).rawValue
        let actualCmd = Agent(rawValue: cmd)?.launchCommand() ?? cmd
        let restore = cmd == "claude" ? ClaudeAccounts.shared.restoreCommand() : (Agent(rawValue: cmd)?.restoreCommand ?? cmd)
        controller.addTab(TabOptions(cwd: p.path, cmd: actualCmd, title: p.name, restoreCmd: restore,
                                     lastActivity: Date()))
        query = ""
        searchFocused = false
        rebuild()
    }

    private func toggleStar(_ p: Project) {
        var next = meta
        var saved = next.byPath[p.path] ?? ProjectMeta()
        saved.starred.toggle()
        next.byPath[p.path] = saved
        Projects.saveMeta(next)
        rebuild()
    }

    /// "flag for review" / "done reviewing". Only the flag changes: unflagged, it's back in its
    /// folder and its place.
    private func toggleFlag(_ p: Project) {
        var next = meta
        next.setFlag(p.path, next.byPath[p.path]?.flagged == nil)
        Projects.saveMeta(next)
        rebuild()
    }

    /// The menu's "move to …": to another section, out of its folder; to its own, left where it is.
    /// A flagged project's own section is its home, the one it's in when not flagged.
    private func move(_ p: Project, to section: ProjectSection) {
        let current = Projects.section(of: p, meta: meta, flag: false)
        commitDrop(p.path, into: section,
                   folder: current == section ? tree.folder(of: p.path, in: section) : nil, snapshotOrder: nil)
    }

    /// Ends whatever drag is in flight by persisting the live order the user can
    /// already see. Every drop target funnels here, so releasing anywhere in the
    /// sidebar sticks instead of snapping back on the next rebuild. A folder isn't
    /// moved live (it would carry its rows across the pointer); it goes to the spot
    /// marked while hovering, if there was one.
    private func endDrag() {
        hoverSection = nil
        let spot = folderSpot
        folderSpot = nil
        switch drag {
        case .project(let path):
            if let section = sectioned.first(where: { $0.1.contains { $0.path == path } })?.0 {
                commitDrop(path, into: section, folder: tree.folder(of: path, in: section),
                           snapshotOrder: projects(in: section).map(\.path))
            } else {
                drag = nil
            }
        case .folder(let id):
            drag = nil
            if let spot, tree.canMove(id, to: spot) { saveTree { $0.move(id, to: spot) } }
        default:
            drag = nil
        }
    }

    /// Hovering a section header parks the row at the top of that section's loose
    /// rows, so a header drop lands where it looks like it will instead of by recency.
    private func liveMove(_ path: String, into section: ProjectSection) {
        if section == .review { return liveFlag(path) }
        liveMove(path, to: section) { $0.place(path, atTopOf: section, order: &$1) }
    }

    /// Hovering a row takes its place: same folder (or loose), right beside it.
    private func liveMove(_ path: String, before targetPath: String, in section: ProjectSection) {
        if section == .review { return liveFlag(path) }
        liveMove(path, to: section) { $0.place(path, nextTo: targetPath, in: section, order: &$1) }
    }

    /// Held over review: review is by flag time, not by hand, so a project arriving goes where
    /// its flag puts it (on top, if it isn't flagged yet) and one already there doesn't move.
    /// Its folder isn't touched: it waits for the flag to clear.
    private func liveFlag(_ path: String) {
        let rows = projects(in: .review)
        guard !rows.contains(where: { $0.path == path }), let p = projects.first(where: { $0.path == path }) else { return }
        let order = Projects.reviewOrder(rows + [p], meta: meta).map(\.path)
        liveMove(path, to: .review) { _, o in o = order }
    }

    /// Hovering a folder's name files the row at the top of that folder.
    private func liveMove(_ path: String, intoFolder id: String) {
        guard let section = tree.folder(id)?.section else { return }
        liveMove(path, to: section) { $0.place(path, atTopOf: id, order: &$1) }
    }

    /// Moves a dragged project in what's drawn — `sectioned` and the live `tree` — leaving
    /// the saving to endDrag. Only writes state that actually changed.
    private func liveMove(_ path: String, to section: ProjectSection,
                          _ change: (inout FolderTree, inout [String]) -> Void) {
        guard let p = projects.first(where: { $0.path == path }),
              let to = sectioned.firstIndex(where: { $0.0 == section }) else { return }
        for i in sectioned.indices where i != to && sectioned[i].1.contains(where: { $0.path == path }) {
            sectioned[i].1.removeAll { $0.path == path }
        }
        var order = sectioned[to].1.map(\.path)
        var next = tree
        change(&next, &order)
        if next != tree { tree = next }
        var byPath = Dictionary(sectioned[to].1.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        byPath[path] = p
        let rows = order.compactMap { byPath[$0] }
        if rows.map(\.path) != sectioned[to].1.map(\.path) { sectioned[to].1 = rows }
    }

    private func commitDrop(_ path: String, into target: ProjectSection, folder: String?, snapshotOrder: [String]?) {
        guard let p = projects.first(where: { $0.path == path }) else {
            drag = nil
            hoverSection = nil
            rebuild()
            return
        }
        var next = meta
        next.drop(p, into: target, folder: folder, order: snapshotOrder)
        Projects.saveMeta(next)
        drag = nil
        hoverSection = nil
        rebuild()
    }
}

/// A menu of (title, action) at the pointer, for a sidebar "+" whose click lets you choose. Built in the click's
/// action, never in a body. NSMenu gives arrow keys, Return and Escape (closes, runs nothing). popUp tracks
/// synchronously; the target is also held until the next menu, so an action dispatched after it returns still lands.
/// `checked`: a pop-up's current choice, ticked and placed under the pointer as a pop-up button does.
@MainActor
enum PointerMenu {
    private static var target: Target?

    static func show(_ items: [(title: String, action: () -> Void)], checked: Int? = nil) {
        let t = Target(items.map(\.action))
        target = t
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (i, item) in items.enumerated() {
            let m = NSMenuItem(title: item.title, action: #selector(Target.run(_:)), keyEquivalent: "")
            m.target = t
            m.tag = i
            if i == checked { m.state = .on }
            menu.addItem(m)
        }
        let current = checked.flatMap { items.indices.contains($0) ? menu.item(at: $0) : nil }
        menu.popUp(positioning: current, at: NSEvent.mouseLocation, in: nil)   // screen coordinates
    }

    @MainActor private final class Target: NSObject {
        let actions: [() -> Void]
        init(_ actions: [() -> Void]) { self.actions = actions }
        @objc func run(_ sender: NSMenuItem) {
            guard actions.indices.contains(sender.tag) else { return }
            actions[sender.tag]()
        }
    }
}

private struct ProjectRow: View, SidebarType {
    @ObservedObject private var type = Typography.shared
    let project: Project
    let starred: Bool
    var flagged: Date? = nil    // flagged for review, when
    var indent: CGFloat = 0     // a step per folder it's inside
    var folder: String? = nil   // the sidebar folder it's filed in, by name
    var expanded = false        // its recent chats are listed under it
    var toggleExpand: (() -> Void)? = nil   // nil: no disclosure
    let open: () -> Void
    let openChat: (String) -> Void   // a tab in the project running this agent command
    let toggleStar: () -> Void
    let toggleFlag: () -> Void
    let move: (ProjectSection) -> Void
    let rename: () -> Void
    let unfile: () -> Void
    @State private var hovering = false

    var body: some View {
        let _ = Perf.projectRowBody()
        HStack(spacing: 6) {
            if AppModel.shared.theme.user.emoticons {
                FolderSymbol(emoji: Emoji.forPath(project.path), path: project.path, name: project.name)
            }
            Text(project.name).font(ui(AppModel.shared.theme.user.chromeSizes ? 12.5 : 11)).lineLimit(1)
            if flagged != nil { Text("⚑").font(ui(9)).foregroundStyle(labelInk()).fixedSize() }
            Spacer(minLength: 0)
            if hovering {
                Button(action: toggleStar) {
                    Text(starred ? "★" : "☆").font(ui(11)).foregroundStyle(labelInk())
                }
                .buttonStyle(.plain)
            }
            // Last, so the star appearing on hover never shifts it. A button of its own: the
            // click stays here and doesn't reach the row's tap (which opens a new chat).
            if let toggleExpand, hovering || expanded {
                Button(action: toggleExpand) {
                    Text(expanded ? "▾" : "▸").font(ui(11)).foregroundStyle(labelInk())
                        .frame(width: 12).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(expanded ? "hide recent chats" : "show recent chats")
            }
        }
        .padding(.leading, 10 + indent).padding(.trailing, 10).padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hovering = $0 }
        .contextMenu {
            ProjectChatsMenu(path: project.path, openChat: openChat)
            Divider()
            Button(starred ? "unstar" : "star", action: toggleStar)
            Button(flagged != nil ? "done reviewing" : "flag for review", action: toggleFlag)
            Button("rename…", action: rename)
            ProjectColorMenu(key: Typography.iconKey(project.path), name: project.name)
            if AppModel.shared.theme.user.emoticons { IconColorMenu(path: project.path, name: project.name) }
            if let folder { Button("take out of “\(folder)”", action: unfile) }
            Divider()
            Button("move to active") { move(.active) }
            Button("move to dormant") { move(.dormant) }
            Button("move to archived") { move(.archived) }
            Divider()
            AgentMenu(dir: { project.path })
            Self.links(project, local: true)
        }
        .help(flagged.map { project.path + "\nflagged " + Self.ago($0) } ?? project.path)
    }

    static func ago(_ date: Date) -> String {
        let age = RecentChats.age(date)
        return age == "now" ? "just now" : age + " ago"
    }

    static func links(_ p: Project, local: Bool) -> some View { ProjectLinksMenu(project: p, local: local) }
}

/// Its folder in Finder, its repo's web page (from the git remote; for another Mac's project, the
/// manifest's). A view of its own for the same reason as ProjectChatsMenu below: the remote lookup
/// stats .git/config, and inline in the .contextMenu builder that ran per row per sidebar render.
private struct ProjectLinksMenu: View {
    let project: Project
    let local: Bool

    var body: some View {
        if local, FileManager.default.fileExists(atPath: project.path + "/.git") {
            // its own branch and folder (claude --worktree): a second agent in the repo that can't collide with the first
            Button("Open Claude in a Worktree") { AppModel.shared.dispatchOpen(project.path, cmd: "claude --worktree" + NewTabs.flags(.claude)) }
        }
        if local {
            Button("Open Folder in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: project.path)) }
        }
        let remote = local ? Manifest.remote(of: project.path) : Manifest.merged.first { $0.path == project.path }?.remote
        if let url = remote.flatMap(ProjectRef.webURL(forRemote:)) {
            Button("Open Repo Page (\(url.host ?? "web"))") { NSWorkspace.shared.open(url) }
        } else {
            Button("No Git Remote") {}.disabled(true)
        }
        // Jobs are the main app's (Knife 2 doesn't sync): from Knife 2 this would rewrite the main
        // app's ~/.knife/manifest.json with only this account's projects.
        if let remote, !Instance.isSecondary {
            let tag = Manifest.tags[remote]
            Menu("Run Jobs On" + (tag.map { " (\($0))" } ?? "")) {
                Button("auto — the executor") { Manifest.setRunOn(remote: remote, tag: nil) }
                ForEach(Manifest.machines, id: \.self) { m in Button(m) { Manifest.setRunOn(remote: remote, tag: m) } }
                Button("cloud — the Claude app, not Knife") { Manifest.setRunOn(remote: remote, tag: "cloud") }
            }
        }
    }
}

/// "Open Agent Here": a new tab in the folder with one agent, or several debating / working together.
/// Views of their own, like ProjectChatsMenu below: `dir` (a tab's live cwd) is read when the menu is
/// built, not in the .contextMenu builder that runs on every render of the row.
private struct AgentMenu: View {
    let dir: () -> String?

    var body: some View {
        if let d = dir() { Menu("Open Agent Here") { AgentMenuItems(dir: { d }) } }
    }
}

private struct AgentMenuItems: View {
    let dir: () -> String

    var body: some View {
        let dir = dir()
        ForEach(Agent.allCases, id: \.self) { a in
            Button(a.label) { AppModel.shared.openAgents([a], in: dir) }
        }
        Divider()
        ForEach(TeamMode.allCases, id: \.self) { m in
            Menu(m.label) {
                Button("Claude + Codex") { AppModel.shared.openAgents([.claude, .codex], in: dir, mode: m) }
                Button("Claude + agy") { AppModel.shared.openAgents([.claude, .agy], in: dir, mode: m) }
                Button("Codex + agy") { AppModel.shared.openAgents([.codex, .agy], in: dir, mode: m) }
                Divider()
                Button("Claude + Codex + Gemini") { AppModel.shared.openAgents([.claude, .codex, .gemini], in: dir, mode: m) }
                Button("All Four") { AppModel.shared.openAgents(Agent.allCases, in: dir, mode: m) }
                Button("Choose Agents…") { AppModel.shared.chooseAgentsAndOpen(in: dir, mode: m) }
            }
        }
        Divider()
        Button("Sign-in & Plans…") { AgentAccountsWindow.shared.show() }
    }
}

/// A project's chats at the top of its right-click menu. Its own view because SwiftUI runs a
/// .contextMenu builder on every render of the row (the sidebar re-renders on a 10 s timer and on
/// hover), but a view's body inside the menu only when the menu is built, once per right-click —
/// so the folder listing and title reads happen then, not per row per render.
private struct ProjectChatsMenu: View {
    let path: String
    let openChat: (String) -> Void

    var body: some View {
        let chats = RecentChats.list(cwd: path)
        // a chat already open in a tab is taken to, not opened twice: two tabs on one session talk over each other
        Button("continue last chat") {
            if let last = chats.first {
                Self.resume(last.id, filesDir: last.accountFilesDir, open: openChat)
            } else {
                openChat("claude -c")
            }
        }
        .disabled(chats.isEmpty)
        Menu("resume chat") {
            if chats.isEmpty { Button("none yet") {}.disabled(true) }
            ForEach(chats) { c in
                let label = (c.title.count > 60 ? String(c.title.prefix(59)) + "…" : c.title) + "   " + RecentChats.age(c.modified)
                Toggle(label, isOn: Binding(get: { AppModel.shared.tab(session: c.id) != nil }, set: { _ in
                    Self.resume(c.id, filesDir: c.accountFilesDir, open: openChat)
                }))
            }
        }
        // a click on the row starts the default agent; here each is named, so "new chat" can't turn out to be agy
        Button("new claude chat") { openChat(Agent.claude.command) }
        if ClaudeAccounts.shared.hasMultiple {
            ForEach(ClaudeAccounts.shared.accounts) { acct in
                Button("new claude chat (\(acct.displayName))") {
                    openChat(ClaudeAccounts.shared.launchCommand(account: acct.id))
                }
            }
        }
        Button("new agy chat") { openChat(Agent.agy.command) }
        if AgyNYC.available, let p = AgyNYC.project(of: path) {
            Button("new agy chat in NYC") { openChat(AgyNYC.launch(project: p)) }
        }
        Button("new codex chat") { openChat(Agent.codex.command) }
    }

    /// To the tab that has this chat, else a new tab resuming it (`open` gets the command).
    static func resume(_ id: String, filesDir: String? = nil, open: (String) -> Void) {
        if let tab = AppModel.shared.tab(session: id) { AppModel.shared.reveal(tab) }
        else { open(ClaudeAccounts.resumeCommand(sessionId: id, filesDir: filesDir)) }
    }
}

/// One of an expanded project's recent chats, under its row: title, ✓ when a tab has it, age.
private struct ChatRow: View, SidebarType {
    @ObservedObject private var type = Typography.shared
    let chat: RecentChat
    let isOpen: Bool
    let indent: CGFloat
    let resume: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(chat.title).font(ui(11)).foregroundStyle(labelInk()).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if isOpen { Text("✓").font(ui(9)).foregroundStyle(labelInk()) }
            Text(RecentChats.age(chat.modified)).font(ui(9)).foregroundStyle(detailInk())
        }
        .padding(.leading, 10 + indent).padding(.trailing, 10).padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture(perform: resume)
        .contextMenu {
            Button("open", action: resume)
            Button("copy session id") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(chat.id, forType: .string)
            }
        }
        .help(chat.title)
    }
}

/// What the sidebar is currently dragging. One value rather than two parallel
/// optionals, so a tab dragged onto a project row (or the reverse) can't be
/// mistaken for a drag of the target's own kind — both payloads are plain text.
enum SidebarDrag: Equatable {
    case tab(Int)
    case project(String)
    case folder(String)   // a sidebar folder's id
}

/// The tab folder's name alert: a new one for a tab, or a rename.
private enum TabFolderNaming {
    case new(Int)
    case rename(TabFolder)

    var title: String { if case .new = self { "new folder" } else { "rename folder" } }
}

/// The folder-name alert: a new folder (in a section, or inside another folder) or a rename.
private enum FolderNaming {
    case new(ProjectSection, parent: String?)
    case rename(SidebarFolder)

    var title: String {
        switch self {
        case .new: "new folder"
        case .rename: "rename folder"
        }
    }
}

/// Job request box: routed to a project and run in a job tab (same path as the phone).
struct JobBox: View, SidebarType {
    @ObservedObject private var type = Typography.shared
    @State private var request = ""

    var body: some View {
        Rectangle().fill(type.sidebarLine).frame(height: 1).padding(.vertical, 6)
        TextField("ask — routed to a project, run in a job tab", text: $request, axis: .vertical)
            .textFieldStyle(.plain).font(ui(11)).lineLimit(1...4)
            .padding(.horizontal, 10).padding(.bottom, 4)
            .onSubmit {
                let t = request.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { AppModel.shared.dispatchJob(t) }
                request = ""
            }
    }
}

/// Live-reorders sidebar tabs: dragging a row over another swaps them as you go.
private struct TabReorderDrop: DropDelegate {
    let targetId: Int
    @Binding var drag: SidebarDrag?
    let controller: KnifeWindowController
    /// Drags only reorder within the group shown on screen: status isn't something you
    /// can drop a tab into, and a cross-group move reshuffled the list mid-drag.
    let sameGroup: (Int, Int) -> Bool
    let over: (Bool) -> Void    // marks the group a tab from elsewhere would be filed in
    let end: () -> Void

    func dropExited(info: DropInfo) { DispatchQueue.main.async { over(false) } }

    func dropEntered(info: DropInfo) {
        DispatchQueue.main.async { over(true) }
        guard case .tab(let from) = drag, from != targetId else { return }
        DispatchQueue.main.async {
            guard sameGroup(from, targetId) else { return }
            controller.moveTab(from, before: targetId)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: drag == nil ? .forbidden : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        // Also accepts project drags: releasing over the tab list must commit
        // them rather than leave the row visually moved but unsaved.
        DispatchQueue.main.async { end() }
        return true
    }
}

/// A group's header (or a folder's quiet line): a dragged tab is filed there, or taken out of its folder.
/// Like every drop target here it ends any drag let go on it.
private struct TabGroupDrop: DropDelegate {
    @Binding var drag: SidebarDrag?
    let over: (Bool) -> Void
    let end: () -> Void

    func dropEntered(info: DropInfo) { DispatchQueue.main.async { over(true) } }
    func dropExited(info: DropInfo) { DispatchQueue.main.async { over(false) } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: drag == nil ? .forbidden : .move) }
    func performDrop(info: DropInfo) -> Bool {
        DispatchQueue.main.async { end() }
        return true
    }
}

private struct ProjectRowDrop: DropDelegate {
    let targetPath: String
    let targetSection: ProjectSection
    @Binding var drag: SidebarDrag?
    let liveMove: (String, String, ProjectSection) -> Void
    let end: () -> Void

    func dropEntered(info: DropInfo) {
        guard case .project(let from) = drag, from != targetPath else { return }
        DispatchQueue.main.async { liveMove(from, targetPath, targetSection) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: drag == nil ? .forbidden : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        DispatchQueue.main.async { end() }
        return true
    }
}

/// Rows that take no drop of their own (a project's chats): releasing over them still commits
/// whatever drag is on, and the cursor reads "move" as it does over the rows around them.
private struct EndDragDrop: DropDelegate {
    @Binding var drag: SidebarDrag?
    let end: () -> Void

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: drag == nil ? .forbidden : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        DispatchQueue.main.async { end() }
        return true
    }
}

private struct ProjectSectionDrop: DropDelegate {
    let target: ProjectSection
    @Binding var drag: SidebarDrag?
    @Binding var hoverSection: ProjectSection?
    @Binding var folderSpot: FolderSpot?
    let canMove: (String, FolderSpot) -> Bool
    let liveMove: (String, ProjectSection) -> Void
    let end: () -> Void

    func dropEntered(info: DropInfo) {
        switch drag {
        case .project(let from):
            DispatchQueue.main.async {
                hoverSection = target
                liveMove(from, target)
            }
        case .folder(let id):
            // to the section's top level — its own section only
            guard canMove(id, .top(target)) else { return }
            DispatchQueue.main.async {
                hoverSection = target
                folderSpot = .top(target)
            }
        default:
            return
        }
    }

    func dropExited(info: DropInfo) {
        DispatchQueue.main.async {
            if hoverSection == target { hoverSection = nil }
            if folderSpot == .top(target) { folderSpot = nil }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: drag == nil ? .forbidden : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        DispatchQueue.main.async { end() }
        return true
    }
}

/// A sidebar folder's name. A project held over it files into it as you go, like the rows. A
/// folder held over it only marks where it would land — above, inside, or below when it's
/// closed — and moves on release: moved live, it would carry its rows across the pointer.
private struct FolderDrop: DropDelegate {
    let folder: SidebarFolder
    let open: Bool
    @Binding var drag: SidebarDrag?
    @Binding var spot: FolderSpot?
    let canMove: (String, FolderSpot) -> Bool
    let fileInto: (String, String) -> Void
    let end: () -> Void

    func dropEntered(info: DropInfo) {
        guard case .project(let path) = drag else { return }
        DispatchQueue.main.async {
            spot = .into(folder.id)
            fileInto(path, folder.id)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if case .folder(let id) = drag {
            let want = FolderSpot.over(folder.id, at: Double(info.location.y / SidebarView.folderRowHeight), open: open)
            let next = canMove(id, want) ? want : nil
            if next != spot { DispatchQueue.main.async { spot = next } }
        }
        return DropProposal(operation: drag == nil ? .forbidden : .move)
    }

    func dropExited(info: DropInfo) {
        let mine: [FolderSpot] = [.before(folder.id), .into(folder.id), .after(folder.id)]
        DispatchQueue.main.async { if let s = spot, mine.contains(s) { spot = nil } }
    }

    func performDrop(info: DropInfo) -> Bool {
        DispatchQueue.main.async { end() }
        return true
    }
}

// ─── Footer: spans the full window width, below sidebar + terminal ───
// Bordered square buttons in groups — view · panels · find · context · setup; a toggle that's
// on draws inverted. Tooltips carry the keyboard shortcut.

struct FooterBar: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var theme = AppModel.shared.theme
    @AppStorage("sidebarCollapsed") private var sidebarCollapsed = false
    @AppStorage("gitPanel") private var gitPanel = false
    @AppStorage("usagePanel") private var usagePanel = false
    @AppStorage("typePanel") private var typePanel = false
    @AppStorage("chatView") private var chatView = false
    @AppStorage("tasksView") private var tasksView = false
    @AppStorage("chatZen") private var chatZen = false
    @AppStorage("resumeAtReset") private var resumeAtReset = true // TabModel.resumeAtReset reads the same key
    @State private var hooksOn = HooksInstaller.installed()
    @AppStorage("chime") private var chime = "" // AppModel.chime reads the same key; "none" is muted
    @State private var executor = AppModel.shared.executor
    @State private var ctxScope: String? = nil
    @AppStorage("questionTimeout") private var questionTimeout: Double = 300 // TabModel.questionTimeout reads the same key
    private static let timeouts: [(String, Double)] = [("off", 0), ("1 min", 60), ("2 min", 120), ("5 min", 300), ("10 min", 600), ("30 min", 1800)]

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if let tab = controller.activeTab {
                            FooterViewSwitch(
                                controller: controller,
                                tab: tab,
                                chatView: $chatView,
                                tasksView: $tasksView,
                                paper: Color(nsColor: theme.nsColor(theme.current.background))
                            )
                            .id(tab.id)
                        } else {
                            HStack(spacing: -1) {
                                btn("terminal", on: !chatView && !controller.showBoard && !controller.showChief && !tasksView, help: "terminal view  ⌘⌥C") {
                                    controller.showBoard = false; controller.showChief = false; tasksView = false; chatView = false
                                }
                                btn("chat", on: chatView && !controller.showBoard && !controller.showChief && !tasksView, help: "chat view  ⌘⌥C") {
                                    controller.showBoard = false; controller.showChief = false; tasksView = false; chatView = true
                                }
                                btn("board", on: controller.showBoard && !controller.showChief && !tasksView, help: "session board  ⌘⇧B") {
                                    tasksView = false; controller.showChief = false; controller.showBoard.toggle()
                                }
                                btn("tasks", on: tasksView && !controller.showChief, help: "task board: project tasks, checklists, decisions  ⌘⌥K") {
                                    controller.showBoard = false; controller.showChief = false; tasksView.toggle()
                                }
                                btn("chief", on: controller.showChief, help: "chief: give it jobs, see what it is doing and what needs you  ⌘⇧M") {
                                    controller.showBoard = false; tasksView = false
                                    if controller.showChief && controller.chiefProjectKey != nil {
                                        controller.chiefProjectKey = nil
                                    } else {
                                        controller.chiefProjectKey = nil
                                        controller.showChief.toggle()
                                    }
                                }
                            }
                        }
                        if chatView && !controller.showBoard && !controller.showChief && !tasksView {
                            btn("zen", on: chatZen, help: "zen: chat shows only your prompts, questions and each turn's final reply") { chatZen.toggle() }
                        }
                        sep
                        btn("sidebar", on: !sidebarCollapsed, help: "sidebar  ⌘B") { sidebarCollapsed.toggle() }
                        btn("git", on: gitPanel, help: "git panel  ⌘⌥B") { gitPanel.toggle() }
                        btn("usage", on: usagePanel, help: "this chat’s cost, and the limits of every AI account  ⌘⌥U") { usagePanel.toggle() }
                        btn("type", on: typePanel, help: "typography: fonts, sizes and colors  ⌥⌘,") { typePanel.toggle() }
                        sep
                        btn("find", help: "find in this tab  ⌘F · next ⌘G") {
                            let item = NSMenuItem()
                            item.tag = NSTextFinder.Action.showFindInterface.rawValue
                            (NSApp.delegate as? AppDelegate)?.find(item)
                        }
                        sep
                        btn("global ctx", on: ctxScope == "global", help: "context shared by every session") {
                            ctxScope = ctxScope == "global" ? nil : "global"
                        }
                        .popover(isPresented: Binding(get: { ctxScope == "global" }, set: { if !$0 { ctxScope = nil } })) {
                            ContextPanel(scope: "global", cwd: nil)
                        }
                        btn("tab ctx", on: ctxScope == "session", help: "context for this tab's session") {
                            ctxScope = ctxScope == "session" ? nil : "session"
                        }
                        .popover(isPresented: Binding(get: { ctxScope == "session" }, set: { if !$0 { ctxScope = nil } })) {
                            ContextPanel(scope: "session", cwd: controller.activeTab?.currentCwd)
                        }
                        sep
                        btn("theme: " + theme.mode.rawValue, help: "cycle auto · light · dark") { theme.cycle() }
                        NewTabsFoot(paper: Color(nsColor: theme.nsColor(theme.current.background)))
                        ClaudeAccountFoot(paper: Color(nsColor: theme.nsColor(theme.current.background)))
                        btn("style: " + theme.user.id, help: "style profile — house: CW&T; plain: no emoticons, no bold, no grey-on-black, 12pt; ghostty: Ghostty colors, JetBrains Mono, Helvetica Now; zach: house colors in Zach's sidebar, dots and chat header") { theme.cycleUser() }
                        btn(!hooksOn ? "alerts off" : chime == "none" ? "alerts muted" : "alerts on", on: hooksOn && chime != "none",
                            help: !hooksOn ? "set up Claude Code’s working and attention alerts"
                                : chime == "none" ? "the chime is muted; tabs still light up — click to hear it again" : "a chime plays when a tab needs you — click to mute it") {
                            if hooksOn { AppModel.muteChime(chime != "none") } else { _ = HooksInstaller.install(); hooksOn = HooksInstaller.installed() }
                        }
                        btn("set default", help: "make Knife the default terminal") { DefaultTerminal.register() }
                        btn(executor ? "jobs: here" : "jobs: off", on: executor, help: "this Mac runs the phone's requests (jobs, project taps) — off when another Mac is the executor") {
                            AppModel.shared.executor.toggle(); executor = AppModel.shared.executor
                        }
                        sep
                        autoPickMenu
                        resumeButton
                    }
                    .padding(1) // room for the button borders, which a scroll view would clip
                }
                if let tab = controller.activeTab, tab.opts.guest == nil { // which agent(s) the tab runs, then its model
                    AgentPicker(tab: tab, paper: Color(nsColor: theme.nsColor(theme.current.background))).id(tab.id)
                }
                if let tab = controller.activeTab {
                    ModelFoot(tab: tab, paper: Color(nsColor: theme.nsColor(theme.current.background)))
                }
                Text("\(Instance.label)v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                    .font(ui(9)).foregroundStyle(theme.faint).fixedSize()
            }
            .padding(.leading, 9).padding(.trailing, 10).padding(.vertical, 4)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { n in
            guard (n.object as? NSWindow) === controller.window else { return }
            hooksOn = HooksInstaller.installed()
        }
    }

    private var sep: some View { Rectangle().fill(Color.primary.opacity(0.15)).frame(width: 1, height: 14) }

    /// Resume at reset (TabModel.armResume): on/off, and while this tab waits out a usage limit, when it goes on.
    private var resumeButton: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let at = controller.activeTab?.resumeAt
            let when = at.map { $0.formatted(Calendar.current.isDateInToday($0) ? .dateTime.hour().minute() : .dateTime.weekday().hour().minute()) }
            btn(when.map { "resumes " + $0 } ?? (resumeAtReset ? "limit: resume" : "limit: wait"), on: resumeAtReset,
                help: "a tab stopped on the usage limit continues by itself when the limit resets") { resumeAtReset.toggle() }
        }
    }

    /// How long an agent's multiple-choice question waits before Knife picks its first option
    /// (TabModel.autoAnswer); while one is pending in this tab the label counts down to it.
    private var autoPickMenu: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in autoPickLabel(now: ctx.date) }
    }

    private func autoPickLabel(now: Date) -> some View {
        let name = Self.timeouts.first { $0.1 == questionTimeout }?.0 ?? "\(Int(questionTimeout))s"
        let left: Int? = controller.activeTab?.askDeadline.map { max(0, Int($0.timeIntervalSince(now).rounded(.up))) }
        let label = left.map { String(format: "auto-pick %d:%02d", $0 / 60, $0 % 60) } ?? ("auto-pick: " + name)
        return Menu {
            ForEach(Self.timeouts, id: \.1) { t in
                Button((t.1 == questionTimeout ? "✓ " : "   ") + t.0) { questionTimeout = t.1 }
            }
        } label: {
            Text(label)
        }
        .menuStyle(.button).menuIndicator(.hidden).fixedSize()
        .buttonStyle(FootButtonStyle(on: left != nil, paper: Color(nsColor: theme.nsColor(theme.current.background))))
        .help("a question left alone this long takes its first (recommended) option")
    }

    private func btn(_ label: String, on: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(label) }
            .buttonStyle(FootButtonStyle(on: on, paper: Color(nsColor: theme.nsColor(theme.current.background))))
            .help(help)
    }
}

/// Observes the active tab's `agents` / `showRawTerminal` so the footer switches smoothly between
/// `terminal | chat` (single agent) and `terminal | team` (multi-agent).
private struct FooterViewSwitch: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var tab: TabModel
    @ObservedObject private var chief = ChiefClient.shared.badge
    @Binding var chatView: Bool
    @Binding var tasksView: Bool
    let paper: Color

    var body: some View {
        let isMulti = tab.isMultiAgent
        HStack(spacing: -1) {
            Button {
                controller.showBoard = false; controller.showChief = false; tasksView = false
                if isMulti { tab.showRawTerminal = true } else { chatView = false }
            } label: { Text("terminal") }
            .buttonStyle(FootButtonStyle(on: (isMulti ? tab.showRawTerminal : !chatView) && !controller.showBoard && !controller.showChief && !tasksView, paper: paper))
            .help("terminal view  ⌘⌥C")

            Button {
                controller.showBoard = false; controller.showChief = false; tasksView = false
                if isMulti { tab.showRawTerminal = false } else { chatView = true }
            } label: { Text(isMulti ? "team" : "chat") }
            .buttonStyle(FootButtonStyle(on: (isMulti ? !tab.showRawTerminal : chatView) && !controller.showBoard && !controller.showChief && !tasksView, paper: paper))
            .help(isMulti ? "multi-agent team view  ⌘⌥C" : "chat view  ⌘⌥C")

            Button {
                tasksView = false; controller.showChief = false; controller.showBoard.toggle()
            } label: { Text("board") }
            .buttonStyle(FootButtonStyle(on: controller.showBoard && !controller.showChief && !tasksView, paper: paper))
            .help("session board  ⌘⇧B")

            Button {
                controller.showBoard = false; controller.showChief = false; tasksView.toggle()
            } label: { Text("tasks") }
            .buttonStyle(FootButtonStyle(on: tasksView && !controller.showChief, paper: paper))
            .help("task board: project tasks, checklists, decisions  ⌘⌥K")

            ChiefFootButton(needsYou: chief.needsYou, on: controller.showChief, paper: paper) {
                controller.showBoard = false; tasksView = false
                if controller.showChief && controller.chiefProjectKey != nil {
                    controller.chiefProjectKey = nil
                } else {
                    controller.chiefProjectKey = nil
                    controller.showChief.toggle()
                }
            }
        }
    }
}

/// The bottom bar's "chief", with how many things need him.
struct ChiefFootButton: View {
    let needsYou: Int
    let on: Bool
    let paper: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(needsYou > 0 ? "chief \(needsYou)" : "chief").monospacedDigit() }
            .buttonStyle(FootButtonStyle(on: on, paper: paper))
            .help((needsYou > 0 ? "chief: \(ChiefWords.needYou(needsYou))" : "chief: give it jobs, see what it is doing and what needs you") + "  ⌘⇧M")
            .accessibilityLabel(needsYou > 0 ? "chief, \(ChiefWords.needYou(needsYou))" : "chief")
    }
}

/// Footer dropdown for switching personal Claude accounts (Auto router vs Account 1 / Account 2)
/// and inspecting live `/usage` across accounts at zero model cost. Hidden when only one account exists.
private struct ClaudeAccountFoot: View {
    @ObservedObject private var accounts = ClaudeAccounts.shared
    let paper: Color

    var body: some View {
        if accounts.hasMultiple {
            Menu {
                Section("Live Usage (no model cost)") {
                    ForEach(accounts.accounts) { a in
                        let star = a.id == accounts.recommendedId ? "★ " : (a.eligible ? "● " : "✖ ")
                        let reset = a.weekReset.isEmpty ? "" : " · resets \(a.weekReset)"
                        Button("\(star)\(a.displayName) — \(a.usageSummary)\(reset)") {}
                            .disabled(true)
                    }
                }
                Section("Route New Claude Tabs") {
                    Button((accounts.mode == "auto" ? "✓ " : "   ") + "Auto Router (soonest reset + 95% handoff)") {
                        accounts.mode = "auto"
                    }
                    ForEach(accounts.accounts) { a in
                        Button((accounts.mode == a.id ? "✓ " : "   ") + a.displayName) {
                            accounts.mode = a.id
                        }
                    }
                }
                Divider()
                Button(accounts.refreshing ? "Refreshing usage…" : "Refresh Usage Now") {
                    accounts.refresh(force: true)
                }
                .disabled(accounts.refreshing)
            } label: {
                Text(accounts.footerLabel + " ▾")
            }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize()
            .buttonStyle(FootButtonStyle(on: accounts.mode == "auto", paper: paper))
            .help("Personal Claude account router (clauto): soonest weekly reset first, auto-handoff at 95%, never spends paid extra usage")
        }
    }
}

/// The active tab's model · effort as a dropdown — per session, since each tab has its own.
/// Empty in a tab with no agent. It also keeps `tab.agent` current, which the Session menu's
/// shortcuts read.
private struct ModelFoot: View {
    @ObservedObject var tab: TabModel
    let paper: Color

    var body: some View {
        HStack(spacing: 0) { // always there, so the task runs before there is anything to show
            if let a = tab.agent {
                Menu { ModelChoices(tab: tab, label: a.label ?? "", codex: a.codex) } label: {
                    Text((a.label ?? "model") + " ▾")
                }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                .buttonStyle(FootButtonStyle(paper: paper))
                .help("this session's model · effort  ⌃⌘1–4 model · ⌥⌘1–5 effort, ⌥⌘0 auto")
            }
        }
        .task(id: tab.id) {
            while !Task.isCancelled {
                var chat: (msgs: [ChatMessage], codex: Bool)?
                if let g = tab.opts.guest {
                    let msgs = Collab.shared.chat(g)
                    if !msgs.isEmpty { chat = (msgs, false) }
                } else {
                    let src = TranscriptReader.source(for: tab, cwd: tab.currentCwd)
                    chat = await Task.detached { TranscriptReader.chat(src) }.value
                }
                guard !Task.isCancelled else { return }
                let now = chat.map { (label: $0.msgs.last { $0.model != nil }?.model, codex: $0.codex) }
                if tab.agent?.label != now?.label || tab.agent?.codex != now?.codex { tab.agent = now }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

/// Square, 1px-bordered, chrome type; hover tints, press darkens, `on` inverts (ink fill, paper text).
/// `wrap` lets a long label (the chat's question options) wrap instead of staying one line.
struct FootButtonStyle: ButtonStyle {
    var on = false
    let paper: Color
    var wrap = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, on: on, paper: paper, wrap: wrap) }

    private struct Face: View {
        let configuration: Configuration
        let on: Bool
        let paper: Color
        let wrap: Bool
        @State private var hover = false

        var body: some View {
            configuration.label
                .font(ui(10)).lineLimit(wrap ? nil : 1).fixedSize(horizontal: !wrap, vertical: true)
                .foregroundStyle(on ? paper : Color.primary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(on ? Color.primary.opacity(configuration.isPressed ? 0.7 : 0.9)
                               : Color.primary.opacity(configuration.isPressed ? 0.16 : hover ? 0.07 : 0))
                .overlay(Rectangle().stroke(Color.primary.opacity(on ? 0.9 : 0.35), lineWidth: 1))
                .contentShape(Rectangle())
                .onHover { hover = $0 }
        }
    }
}

struct TabRow: View, SidebarType {
    @ObservedObject var tab: TabModel
    @ObservedObject var theme = AppModel.shared.theme
    let active: Bool
    /// The header it's listed under, whose name the label doesn't repeat (TabGroups.label).
    var groupName: String? = nil
    var indent: CGFloat = 0     // one step in when nested under active / dormant
    let activate: () -> Void
    let close: () -> Void
    let rename: () -> Void
    @State private var hovering = false

    private var accent: Color { theme.accentColor }

    var body: some View {
        let _ = Perf.tabRowBody()
        let urgency = tab.urgency
        HStack(spacing: 6) {
            PulseDot(color: urgency.color(theme), size: 6, pulsing: urgency == .working)
            if theme.user.emoticons {
                FolderSymbol(emoji: tab.emoji, path: tab.opts.cwd, name: tab.title, own: tab.isWatcher ? Watcher.symbol : nil)
            }
            label.font(ui(11, bold: active)).lineLimit(1).truncationMode(.tail)
                .foregroundStyle(active ? theme.tabActive : labelInk(theme.tabInactive))
            Spacer(minLength: 0)
            if tab.opts.guest != nil { Text(tab.opts.machine ?? "shared").font(mono(9)).foregroundStyle(labelInk()) }
            if hovering {
                Button(action: close) {
                    Text("×").font(ui(11)).foregroundStyle(labelInk(theme.muted))
                }
                .buttonStyle(.plain)
            } else if let word = urgency.word {
                Text(word)
                    .font(ui(9)).fixedSize()
                    .foregroundStyle(urgency == .needsYou ? AnyShapeStyle(theme.attentionColor) : AnyShapeStyle(Typography.shared.sidebarSecondary))
            }
        }
        .padding(.leading, 10 + indent).padding(.trailing, 10).padding(.vertical, 4)
        .background(active ? Typography.shared.sidebarSelection() : Color.clear)
        .overlay(alignment: .leading) {
            if active { Rectangle().fill(accent).frame(width: 3) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // The second click of a double-click renames; the first already activated, which is harmless.
            if (NSApp.currentEvent?.clickCount ?? 1) > 1 { rename() } else { activate() }
        }
        .onHover { hovering = $0 }
        .help(tab.displayTitle)
    }

    /// "name | context", one Text so the tail truncates the context and never the name.
    /// Under a header with the tab's own name, just the context.
    private var label: Text {
        let (name, context) = groupName.map { TabGroups.label(title: tab.title, context: tab.context, groupName: $0) }
            ?? (tab.title, tab.context)
        // a watcher is always on the same thing: its terminal title would only say "watcher" again
        guard let c = context, !tab.isWatcher || tab.contextPinned else { return Text(name) }
        return Text(name) + Text(" | " + c).font(ui(11))
            .foregroundColor(active ? Typography.shared.sidebarSecondary : Typography.shared.sidebarTertiary)
    }

}

extension TabUrgency {
    /// The row's word. Orange is only ever "needs you"; finished work is grey, and goes once you've looked.
    var word: String? {
        switch self {
        case .needsYou: "needs you"
        case .finished: "done"
        case .working: "working…"
        case .none: nil
        }
    }

    @MainActor
    func color(_ theme: ThemeManager) -> Color {
        switch self {
        case .needsYou: theme.attentionColor
        case .finished: Color(nsColor: .secondaryLabelColor)
        case .working: theme.accentColor
        case .none: .clear
        }
    }
}

/// Right-click on a tab that needs you, or is done and unseen: you've dealt with it. Its own view so it watches the tab.
private struct MarkDoneItem: View {
    @ObservedObject var tab: TabModel
    var body: some View {
        if tab.urgency == .needsYou || tab.urgency == .finished { Button("Mark as Done") { tab.markDone() } }
    }
}

struct ContextPanel: View {
    let scope: String
    let cwd: String?
    @ObservedObject var theme = AppModel.shared.theme

    var body: some View {
        let home = NSHomeDirectory()
        let result = scope == "global" ? (cwd: nil as String?, files: ContextFiles.global()) : ContextFiles.session(cwd: cwd)
        let short = { (p: String) -> String in p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p }
        return VStack(alignment: .leading, spacing: 6) {
            Text(scope == "global" ? "loaded into every session"
                 : "loaded by this tab" + (result.cwd.map { " — " + short($0) } ?? ""))
                .font(ui(10, bold: true))
            if result.files.isEmpty {
                Text(scope == "global" ? "no global context files"
                     : (cwd != nil ? "no project context files" : "no shell running in this tab"))
                    .font(ui(10)).foregroundStyle(theme.muted)
            }
            ForEach(result.files) { f in
                Button(action: { NSWorkspace.shared.open(URL(fileURLWithPath: f.path)) }) {
                    HStack(spacing: 8) {
                        Text((f.path as NSString).lastPathComponent).font(ui(10, bold: true))
                        Text(short((f.path as NSString).deletingLastPathComponent)).font(ui(9)).foregroundStyle(theme.muted).lineLimit(1)
                        Spacer()
                        Text(f.size < 1024 ? "\(f.size)b" : String(format: "%.1fk", Double(f.size) / 1024))
                            .font(ui(9)).foregroundStyle(theme.faint)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(minWidth: 300, alignment: .leading)
    }
}

/// In the footer: which agent(s) this tab runs. Click an agent to add it, click again to
/// drop it; one agent is its own CLI, two or more debate, none is a plain shell.
struct AgentPicker: View {
    @ObservedObject var tab: TabModel
    let paper: Color
    @ObservedObject private var catalog = TeamModelCatalog.shared

    private var summary: String {
        tab.agents.isEmpty ? "shell" : tab.agents.map(\.rawValue).joined(separator: " + ") + (tab.agents.count > 1 ? " · " + tab.mode.rawValue : "")
    }

    var body: some View {
        Menu {
            ForEach(Agent.allCases, id: \.self) { a in
                Button(action: { AppModel.shared.toggleAgent(a, in: tab) }) {
                    if tab.agents.contains(a) { Label(a.label, systemImage: "checkmark") } else { Text(a.label) }
                }
            }
            Divider()
            ForEach(TeamMode.allCases, id: \.self) { m in
                Button(action: { AppModel.shared.setMode(m, in: tab) }) {
                    if tab.mode == m { Label("\(m.label) — \(m.blurb)", systemImage: "checkmark") } else { Text("\(m.label) — \(m.blurb)") }
                }
            }
            if tab.isMultiAgent {
                Divider()
                Section("Model & Effort") {
                    ForEach(tab.agents, id: \.self) { a in
                        let lbl = catalog.displayLabel(for: a.rawValue, dir: tab.debateDir)
                        Menu(lbl.map { "\(a.rawValue) · \($0)" } ?? a.rawValue) {
                            AgentModelMenuContent(agent: a, dir: tab.debateDir, sessionModel: nil)
                        }
                    }
                }
            }
            Divider()
            Button("Sign-in & Plans…") { AgentAccountsWindow.shared.show() }
        } label: {
            Text(summary + " ▾")
        }
        .menuStyle(.button).menuIndicator(.hidden).fixedSize()
        .buttonStyle(FootButtonStyle(paper: paper))
        .help("the agent(s) this tab runs — one is its own CLI, two or more work as a team")
    }
}
