import AppKit
import SwiftUI
import Combine

@MainActor
final class KnifeWindowController: NSWindowController, NSWindowDelegate, ObservableObject {
    @Published var tabs: [TabModel] = [] { didSet { regroup() } }
    @Published var activeId: Int?
    @Published var showBoard = false
    @Published var showChief = false
    /// The folder whose Chief is shown (its `TabGroupID.key`); nil: all of them.
    @Published var chiefProjectKey: String? = nil
    /// The new-project sheet that's up, if one is (NewProject.swift).
    @Published var projectSheet: ProjectSheet?

    func openChief(projectKey: String? = nil) {
        UserDefaults.standard.set(false, forKey: "tasksView")
        showBoard = false
        chiefProjectKey = projectKey
        showChief = true
    }

    /// Leave Chief, the session board, and the tasks board so the active tab is shown.
    func showActiveTab() {
        if showBoard { showBoard = false }
        if showChief { showChief = false }
        if UserDefaults.standard.bool(forKey: "tasksView") {
            UserDefaults.standard.set(false, forKey: "tasksView")
        }
    }
    var chatPanes = 0 // ChatPanes up (not their terminal fallback): a count, since tab switches overlap appear/disappear
    var chatShowing: Bool { chatPanes > 0 } // ⌘F/⌘G go to the chat's find bar
    /// The untouched shell a fresh window opens with; replaced by the first real tab.
    var defaultTabId: Int?
    /// The sidebar groups tabs by repo and ranks the groups by status; a tab changing
    /// either has to re-render the list itself, not just that row.
    private var statusWatch: [Int: AnyCancellable] = [:]
    private var perfWatch: AnyCancellable?   // Perf.windowChanges, only with perfLog on
    /// The sidebar's tab list exactly as drawn (TabGroups.tiers). Stored, not computed:
    /// group order depends on lastActivity, which moves on every keystroke without telling
    /// anyone, so a computed order could differ from the one on screen. regroup() is the
    /// only writer: on a tab added, closed or moved, a tab's repo or status changing, the
    /// freeze, and the app's 15 s timer.
    @Published private(set) var tabTiers: [TabTierSection] = []
    /// The repo groups in drawn order, active's then dormant's.
    var tabSections: [TabSection] { tabTiers.flatMap(\.repos) }
    /// Set while the pointer is over the tab list (see TabGroupFreeze).
    private var tabFreeze: TabGroupFreeze?
    /// The tabs shown in this window, for Back / Forward (see TabHistory).
    private var history = TabHistory()

    var activeTab: TabModel? { tabs.first { $0.id == activeId } }

    /// Tabs in the order the sidebar draws them, folded groups included. ⌘1–9, ⌘⇧[ ]
    /// and the tab ⌘W lands on follow this, not `tabs` itself.
    var sidebarOrder: [TabModel] {
        let byId = Dictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return tabSections.flatMap(\.ids).compactMap { byId[$0] }
    }

    func regroup() {
        let sort = TabGroups.sort
        let pinned = sort == .manual ? tabSections.map(\.id) : []
        let next = TabGroups.tiers(tabs.map(\.groupMember), sort: sort, pinned: pinned,
                                   folders: TabFolders.list.folders.map(\.group.key), frozen: tabFreeze)
        if next != tabTiers { tabTiers = next }
    }

    /// Re-sort immediately, even if the pointer is over the sidebar: the sort setting changed, or you moved a tab or a folder.
    func applyTabGroupSort() {
        let wasFrozen = tabFreeze != nil
        tabFreeze = nil
        regroup()
        if wasFrozen { tabFreeze = TabGroupFreeze(tabTiers) }
    }

    // ─── Folders (TabFolders) ───

    /// Lists tabs in a folder, or (nil) back under their projects. By hand: where they stay, whatever
    /// Organize Tabs thinks. A project's watcher isn't filed: it stays at the top of its project.
    func file(_ ids: [Int], into folder: String?, byHand: Bool = true) {
        for t in tabs where ids.contains(t.id) && !t.isWatcher { t.opts.folder = folder; if byHand { t.opts.placed = true } }
        foldersChanged()
    }

    /// Into the folder of that name, made if there isn't one.
    func file(_ ids: [Int], intoFolderNamed name: String, byHand: Bool = true) {
        if let f = TabFolders.list.named(name) { file(ids, into: f.id, byHand: byHand) }
    }

    func renameFolder(_ id: String, to name: String) { TabFolders.list.rename(id, to: name); foldersChanged() }
    func moveFolder(_ id: String, by step: Int) { TabFolders.list.move(id, by: step); foldersChanged() }
    /// The folder goes, its tabs go back under their projects.
    func ungroupFolder(_ id: String) { file(tabs.filter { $0.opts.folder == id }.map(\.id), into: nil, byHand: false) }

    /// Closes the folder's tabs, landing on a tab outside it first, so none of them is opened (and its agent
    /// started) on the way through.
    func closeFolder(_ id: String) {
        let gone = tabs.filter { $0.opts.folder == id }.map(\.id)
        if let a = activeId, gone.contains(a), let next = sidebarOrder.first(where: { !gone.contains($0.id) && $0.deferredCmd == nil })
            ?? sidebarOrder.first(where: { !gone.contains($0.id) }) { activate(next.id) }
        for id in gone { closeTab(id) }
    }

    private func foldersChanged() {
        TabFolders.list.prune(used: Set((AppModel.shared.windows.contains { $0 === self } ? AppModel.shared.windows : [self]).flatMap(\.tabs).compactMap(\.opts.folder)))
        applyTabGroupSort()
        AppModel.shared.saveSessionSoon()
    }

    /// What Organize Tabs changed, to put back: every folder as it was, and where each tab was.
    @Published private(set) var organizeUndo: (folders: TabFolderList, tabs: [Int: (folder: String?, placed: Bool)])?

    /// Files tabs as the sheet left them. `byHand`: the ones you moved there yourself.
    func organize(_ groups: [(name: String, ids: [Int])], byHand: Set<Int>) {
        organizeUndo = (TabFolders.list, Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, ($0.opts.folder, $0.opts.placed)) }))
        var at: [Int: String] = [:]
        for g in groups { if let f = TabFolders.list.named(g.name) { for id in g.ids { at[id] = f.id } } }
        for t in tabs where !t.isWatcher && !t.opts.placed {
            t.opts.folder = at[t.id]
            if byHand.contains(t.id) { t.opts.placed = true }
        }
        foldersChanged()
    }

    /// Tabs opened since stay where they are.
    func undoOrganize() {
        guard let was = organizeUndo else { return }
        organizeUndo = nil
        let since = TabFolders.list.folders.filter { f in !was.folders.folders.contains { $0.id == f.id } }
        TabFolders.list.folders = was.folders.folders + since
        for t in tabs { if let w = was.tabs[t.id] { t.opts.folder = w.folder; t.opts.placed = w.placed } }
        foldersChanged()
    }

    /// The Organize Tabs sheet is up (OrganizeTabs.swift).
    @Published var organizing = false

    /// The sidebar's hover: freeze what's on screen, or let it catch up.
    func freezeTabGroups(_ on: Bool) {
        tabFreeze = on ? TabGroupFreeze(tabTiers) : nil
        regroup()
    }

    /// View › Fold All / Unfold All Groups, and a tier or repo header's right-click. The fold set
    /// is the sidebar's @AppStorage, which redraws on the change.
    func foldAllTabGroups() {
        let d = UserDefaults.standard
        d.set(TabGroups.foldingAll(tabTiers, folded: d.string(forKey: TabGroups.foldsKey) ?? ""), forKey: TabGroups.foldsKey)
    }

    func unfoldAllTabGroups() { UserDefaults.standard.set(TabGroups.unfoldedAll, forKey: TabGroups.foldsKey) }

    /// The app's 15 s timer: pick up a cd the shell didn't announce, move tabs whose day is up to
    /// dormant (or typed into back to active), and re-rank groups whose recency has changed.
    func refreshTabGroups() {
        for t in tabs { t.refreshRepoGroup() }
        regroup()
    }

    convenience init(bounds: NSRect?) {
        let rect = bounds ?? NSRect(x: 0, y: 0, width: 1100, height: 700)
        let win = NSWindow(contentRect: rect,
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.tabbingMode = .disallowed
        win.minSize = NSSize(width: 400, height: 240)
        win.isReleasedWhenClosed = false
        self.init(window: win)
        win.delegate = self
        if Perf.on { perfWatch = objectWillChange.sink { _ in Perf.windowChanges &+= 1 } }
        win.backgroundColor = AppModel.shared.theme.nsColor(AppModel.shared.theme.current.background)
        win.contentView = NSHostingView(rootView: ContentView(controller: self))
        if bounds != nil { win.setFrame(rect, display: true) } else { win.center() }
    }

    @discardableResult
    func addTab(_ opts: TabOptions = TabOptions(), activateIt: Bool = true) -> TabModel {
        let tab = TabModel(id: AppModel.shared.takeTabId(), opts: opts)
        tabs.append(tab)
        statusWatch[tab.id] = Publishers.Merge(
            Publishers.Merge3(
                tab.$repoGroup.dropFirst().removeDuplicates().map { _ in () },
                tab.$attention.dropFirst().removeDuplicates().map { _ in () },
                tab.$working.dropFirst().removeDuplicates().map { _ in () }),
            Publishers.Merge3(
                tab.$status.dropFirst().removeDuplicates().map { _ in () },
                tab.$asks.dropFirst().removeDuplicates().map { _ in () },
                tab.$askPending.dropFirst().removeDuplicates().map { _ in () }))
            // @Published fires in willSet, before the tab holds the new value: regroup after it lands
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.regroup(); self?.objectWillChange.send() }
        AppModel.shared.tabOpened(tab, in: self)
        if activateIt {
            showActiveTab()
            activate(tab.id)
        }
        return tab
    }

    /// A tab asked for by hand: `agent` (nil: a plain shell) starts where a plain shell would, and comes back
    /// on relaunch the way a project's agent tab does — Claude its own chat once the hooks have named it,
    /// else `claude -c`; agy `agy -c`; codex `codex resume --last`.
    /// `model`: for this tab only; nil is the default for new tabs.
    func newTab(_ agent: Agent?, claudeAccount: String? = nil, model: AgentModelFamily? = nil) {
        if agent == .claude {
            let cmd = ClaudeAccounts.shared.launchCommand(account: claudeAccount, model: model)
            let res = ClaudeAccounts.shared.restoreCommand(account: claudeAccount)
            addTab(TabOptions(cmd: cmd, restoreCmd: res, lastActivity: Date()))
            return
        }
        addTab(agent.map { TabOptions(cmd: $0.launchCommand(model: model), restoreCmd: $0.restoreCommand, lastActivity: Date()) } ?? TabOptions())
    }

    /// agy on the HQ mini in New York (AgyNYC), in its home folder.
    func newAgyNYCTab() {
        let cmd = AgyNYC.launch()
        addTab(TabOptions(cmd: cmd, shownTitle: AgyNYC.title, restoreCmd: cmd, lastActivity: Date()))
    }

    func activate(_ id: Int) {
        guard let t = tabs.first(where: { $0.id == id }) else { return }
        if activeId != id { activeId = id }
        // Restoring a session adds its tabs without activating them; only the one it lands on is
        // recorded, so Back starts from there. A step through history lands on its own entry,
        // which visit() drops.
        history.visit(id)
        if t.deferredCmd != nil {
            // a dormant tab restored without its agent: start it once the tab has stayed open a
            // beat, so stepping past it with ⌘⇧] doesn't
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak t] in
                guard let self, let t, self.activeId == t.id else { return }
                t.startDeferred()
            }
        }
        if let cwd = activeTab?.opts.cwd { Projects.touch(cwd) } // switching to a tab = using its project
        if NSApp.isActive, window?.isKeyWindow ?? false, t.attention {
            t.seen()
            t.status = t.needsYou ? .needsInput : t.working ? .working : .idle // looking at a prompt doesn't answer it
        }
        AppModel.shared.saveSessionSoon()
        ChiefClient.shared.notifyFocus(tabId: id, appActive: NSApp.isActive)
    }

    func closeTab(_ id: Int, keepAlive: Bool = false) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let shown = sidebarOrder
        let pos = shown.firstIndex { $0.id == id } ?? 0
        let tab = tabs.remove(at: idx)
        statusWatch.removeValue(forKey: id)
        if !keepAlive {
            tab.terminate()
            AppModel.shared.tabClosed(tab)
            if tab.opts.folder != nil { foldersChanged() } // its last tab takes the folder with it
        }
        if tabs.isEmpty {
            if keepAlive || AppModel.shared.windows.count > 1 {
                window?.close()
            } else {
                addTab()
                defaultTabId = activeId
            }
            return
        }
        if activeId == id {
            // The row below it in the sidebar takes over (the one above, if it was last).
            let rest = shown.filter { $0.id != id }
            activate(rest[min(pos, rest.count - 1)].id)
        }
        AppModel.shared.saveSessionSoon()
        ChiefClient.shared.notifyFocus(tabId: id, appActive: NSApp.isActive)
    }

    /// Put text where you're typing in the active tab, without sending it (sidebar prompts and
    /// clips). Chat view up → its composer's draft. Claude Code → typed, since it reads a fast
    /// burst as a paste and tags it <pasted_content> (see typeLine). Anything else → pasted.
    func insertIntoActiveTab(_ text: String) {
        guard let tab = activeTab, !text.isEmpty else { return }
        if chatShowing && !showBoard {
            NotificationCenter.default.post(name: .knifeChatInsert, object: self, userInfo: ["text": text])
            return
        }
        // by executable path in one pass over the process table: claude renames its process to
        // its version, and a pgrep would be a subprocess
        let pid = tab.shellPid
        if pid > 0, TabModel.agentsByShell([pid])[pid] == "claude" { tab.view.typeText(text) } else { tab.view.pasteText(text) }
        if let w = window, tab.view.window === w { w.makeFirstResponder(tab.view) }
    }

    func moveTab(_ id: Int, before targetId: Int) {
        guard id != targetId,
              let from = tabs.firstIndex(where: { $0.id == id }),
              let to = tabs.firstIndex(where: { $0.id == targetId }) else { return }
        tabs.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        AppModel.shared.saveSessionSoon()
        ChiefClient.shared.notifyFocus(tabId: id, appActive: NSApp.isActive)
    }

    /// View › Back / Forward (⌘[ / ⌘]): -1 or +1 through the tabs this window has shown,
    /// past closed ones. A tab in a folded group opens its group, as any activation does.
    func stepHistory(_ dir: Int) {
        let open = Set(tabs.map(\.id))
        if let id = history.step(dir, current: activeId, isOpen: open.contains) { activate(id) }
    }

    func canStepHistory(_ dir: Int) -> Bool {
        let open = Set(tabs.map(\.id))
        return history.target(dir, current: activeId, isOpen: open.contains) != nil
    }

    func cycle(_ dir: Int) {
        let order = sidebarOrder
        guard let cur = activeId, let i = order.firstIndex(where: { $0.id == cur }) else { return }
        activate(order[(i + dir + order.count) % order.count].id)
    }

    func windowWillClose(_ notification: Notification) {
        AppModel.shared.windowClosing(self)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let t = activeTab, t.attention {
            t.seen()
            t.status = t.needsYou ? .needsInput : t.working ? .working : .idle // looking at a prompt doesn't answer it
        }
        AppModel.shared.mostRecentWindow = self
        ChiefClient.shared.notifyFocus(tabId: activeId, appActive: NSApp.isActive)
    }

    func windowDidMove(_ notification: Notification) { AppModel.shared.saveSessionSoon() }
    func windowDidResize(_ notification: Notification) { AppModel.shared.saveSessionSoon() }
}
