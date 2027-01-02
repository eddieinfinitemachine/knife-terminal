import AppKit
import KnifeKit
import Security

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let theme = ThemeManager()
    let prompts = PromptStore(path: Manifest.dir + "/prompts.json")
    let clips = ClipPile(path: Manifest.dir + "/clips.json")
    var windows: [KnifeWindowController] = []
    weak var mostRecentWindow: KnifeWindowController?
    /// Carried on from the last launch (TabIds), so a KNIFE_TAB left in some long-lived process never names a new tab.
    private var nextTabId = TabIds.first(saved: UserDefaults.standard.object(forKey: "knife.nextTabId") as? Int,
                                         base: Manifest.tabIdBase)
    private var owner: [Int: KnifeWindowController] = [:] // tab id → window
    private var tabById: [Int: TabModel] = [:]
    var sync: SyncPublisher?
    private var socket: UnixSocketServer?
    private var napBlocker: NSObjectProtocol?
    private var saveTimer: Timer?
    private var debounceTimer: Timer?
    private var backgroundTimer: Timer?
    private var backgroundScanning = false
    private var agyScanning = false              // an agy title pass is out (refreshAgyTitles)
    private var agyAgain = false                 // a pass was asked for while one was out: run another after it
    private var agySoon: [Int: DispatchWorkItem] = [:] // per tab: a pass 1 s after its last agy hook
    private var agyDBError: String?              // what SessionLog last said about agy's summaries db

    func takeTabId() -> Int {
        let id = nextTabId
        nextTabId = TabIds.after(id, base: Manifest.tabIdBase)
        UserDefaults.standard.set(nextTabId, forKey: "knife.nextTabId")
        return id
    }

    func tab(_ id: Int) -> TabModel? { tabById[id] }
    func window(of tab: TabModel) -> KnifeWindowController? { owner[tab.id] }

    /// The tab, in any window, that has this Claude session open (from its hooks).
    func tab(session id: String) -> TabModel? { tabById.values.first { $0.sessionId == id } }

    /// Update how sidebar tab groups sort across every open window.
    func setTabGroupSort(_ sort: TabGroupSort) {
        TabGroups.sort = sort
        for wc in windows { wc.applyTabGroupSort() }
    }

    /// Bring a tab forward: its window to the front, the tab active.
    func reveal(_ tab: TabModel) {
        guard let wc = owner[tab.id] else { return }
        wc.showActiveTab()
        wc.activate(tab.id)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    /// The window to talk to: key, else most recently used, else any.
    func frontWindow() -> KnifeWindowController? {
        if let k = NSApp.keyWindow, let wc = windows.first(where: { $0.window == k }) { return wc }
        if let m = mostRecentWindow, windows.contains(where: { $0 === m }) { return m }
        return windows.last
    }

    // ─── Lifecycle ───

    func start() {
        socket = UnixSocketServer(path: Instance.socketPath) { [weak self] msg in
            DispatchQueue.main.sync { self?.handleSocketMessage(msg) }   // sync: the reply goes back on the same connection
        }
        socket?.start()
        // App Nap suspends the process when every window is occluded, so socket
        // "open" pings from the Finder quick action would sit unhandled until focus.
        napBlocker = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "terminal sessions + socket server")
        HooksInstaller.upgrade()
        restoreSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { AppModel.shared.refreshAgyTitles() } // restored agy tabs
        saveTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            Task { @MainActor in
                AppModel.shared.refreshAgyTitles { AppModel.shared.saveSession() } // the save sees this pass's conversations
                Perf.flush()
                for wc in AppModel.shared.windows { wc.refreshTabGroups() } // a cd, and groups reordered by recency
                AppModel.shared.checkSocket()
            }
        }
        backgroundTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.scanBackgroundCommands() }
        }
        if Self.syncAllowed {
            let publisher = SyncPublisher()
            sync = publisher
            publisher.start()
        }
        if !Instance.isSecondary {
            ChiefClient.shared.start()
            ChiefBridge.shared.start()
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    ChiefClient.shared.notifyFocus(tabId: AppModel.shared.frontWindow()?.activeId, appActive: true)
                }
            }
            NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    ChiefClient.shared.notifyFocus(tabId: AppModel.shared.frontWindow()?.activeId, appActive: false)
                }
            }
        }
    }

    /// After joining or leaving another Mac's zone: a fresh publisher against the new zone.
    func restartSync() {
        sync?.stop()
        Collab.shared.dropMirrors() // they belong to the zone we are leaving
        guard Self.syncAllowed else { sync = nil; return }
        let publisher = SyncPublisher()
        sync = publisher
        publisher.start()
    }

    /// CKContainer(identifier:) kills the process when the binary isn't signed
    /// with the iCloud entitlement (e.g. unsigned local builds) — check first.
    private static var hasCloudKitEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) != nil
    }

    /// Whether this app publishes to iCloud at all. A second Knife (another Claude account) never
    /// syncs: the phone mirror and the job runner are the main app's, and two publishers would
    /// collide on tab ids (both instances on one Mac share Manifest.tabIdBase).
    static var syncAllowed: Bool { hasCloudKitEntitlement && !Instance.isSecondary }

    func checkSocket() { socket?.rebindIfNeeded() }

    func shutdown() {
        saveSession("quit")
        quitSaved = true
        socket?.stop()
        for wc in windows { for t in wc.tabs { t.terminate() } }
    }

    func tabOpened(_ tab: TabModel, in wc: KnifeWindowController) {
        owner[tab.id] = wc
        tabById[tab.id] = tab
        saveSessionSoon()
        sync?.tabOpened(tab)
    }

    /// `byUser`: this tab was closed on purpose, not swept up by its window closing or a quit.
    func tabClosed(_ tab: TabModel, byUser: Bool = true) {
        owner.removeValue(forKey: tab.id)
        tabById.removeValue(forKey: tab.id)
        agents.removeValue(forKey: tab.id)
        mainDone.remove(tab.id)
        pendingStop[tab.id]?.cancel(); pendingStop.removeValue(forKey: tab.id)
        clearAgy(tab.id); lastHook.removeValue(forKey: tab.id)
        UsageStore.shared.forget(tab: tab.id)
        tab.background = BackgroundWork()
        saveSessionSoon()
        sync?.tabClosed(tab.id)
        Collab.shared.tabClosed(tab, byUser: byUser)
    }

    func processExited(tabId: Int) {
        guard let wc = owner[tabId] else { return }
        wc.closeTab(tabId)
    }

    func windowClosing(_ wc: KnifeWindowController) {
        saveSession("window closing") // capture before the tabs die
        for t in wc.tabs { t.terminate(); tabClosed(t, byUser: false) }
        wc.tabs.removeAll()
        windows.removeAll { $0 === wc }
        // a mini terminal still open keeps the app (and whatever it is running) alive; the app
        // then quits when the last window closes (applicationShouldTerminateAfterLastWindowClosed)
        if windows.isEmpty && minis.isEmpty { NSApp.terminate(nil) }
    }

    @discardableResult
    func newWindow(bounds: NSRect? = nil, withTab: Bool = true) -> KnifeWindowController {
        let wc = KnifeWindowController(bounds: bounds)
        windows.append(wc)
        wc.showWindow(nil)
        if withTab {
            wc.addTab()
            wc.defaultTabId = wc.activeId
        }
        return wc
    }

    // ─── Mini popout terminals (⌘N): plain shells, not saved or mirrored ───

    var minis: [MiniTermController] = []

    func newMiniTerm() {
        minis.append(MiniTermController())
    }

    func miniClosed(_ m: MiniTermController) {
        minis.removeAll { $0 === m }
    }

    // ─── Open requests (files, urls, socket "open <dir>") ───

    struct OpenRequest { var cwd: String?; var cmd: String?; var title: String? }

    func openRequest(for target: String) -> OpenRequest? {
        if target.hasPrefix("ssh://") || target.hasPrefix("telnet://") {
            guard let u = URL(string: target), let host = u.host else { return nil }
            let user = u.user.map { $0 + "@" } ?? ""
            let scheme = u.scheme ?? "ssh"
            var port = ""
            if let p = u.port { port = scheme == "ssh" ? " -p \(p)" : " \(p)" }
            return OpenRequest(cwd: nil, cmd: "\(scheme) \(user)\(host)\(port)", title: host)
        }
        if target.hasPrefix("x-man-page://") {
            let page = target.replacingOccurrences(of: "x-man-page://", with: "")
            return OpenRequest(cwd: nil, cmd: "man " + page, title: "man " + page)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target, isDirectory: &isDir) else { return nil }
        if isDir.boolValue {
            return OpenRequest(cwd: target, cmd: nil, title: (target as NSString).lastPathComponent)
        }
        return OpenRequest(cwd: (target as NSString).deletingLastPathComponent,
                           cmd: shellQuote(target), title: (target as NSString).lastPathComponent)
    }

    func dispatchOpen(_ target: String, cmd: String? = nil) {
        guard var req = openRequest(for: target) else { return }
        if let cmd { req.cmd = Agent(rawValue: cmd)?.launchCommand() ?? cmd }
        if let cwd = req.cwd { Projects.touch(cwd) }
        let wc = frontWindow() ?? newWindow(withTab: false)
        let restore: String? = (cmd == "claude")
            ? ClaudeAccounts.shared.restoreCommand()
            : cmd.flatMap { Agent(rawValue: $0)?.restoreCommand }
        wc.addTab(TabOptions(cwd: req.cwd, cmd: req.cmd, title: req.title,
                             restoreCmd: restore,
                             lastActivity: Date()))
    }

    // ─── Jobs: the executor runs each request in its own tab (knife-job.sh) ───

    private var jobScript: String { Bundle.main.path(forResource: Manifest.scriptName, ofType: "sh") ?? "" }

    /// Whether this Mac takes the phone's requests (jobs, project taps). Off on a
    /// Mac that only mirrors its own tabs while another one is the executor.
    var executor: Bool {
        get { UserDefaults.standard.object(forKey: "knife.executor") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "knife.executor") }
    }

    /// `here`: forwarded from the executor after routing — run it, don't route elsewhere again.
    func dispatchJob(_ text: String, here: Bool = false) {
        let wc = frontWindow() ?? newWindow(withTab: false)
        wc.addTab(TabOptions(cwd: Manifest.dir + "/jobs",
                             cmd: "\(here ? "KNIFE_HERE=1 " : "")bash \(shellQuote(jobScript)) run \(shellQuote(text))",
                             title: "job: " + String(text.prefix(40))), activateIt: false)
    }

    /// Open a project by a path from any machine's manifest entry: this
    /// machine's checkout when it has one, else clone it first (a lazy clone
    /// on first use — the manifest carries the remote, not the checkout).
    /// False when there is nothing to open: no folder here and no remote to clone.
    @discardableResult
    func openProject(_ path: String, cmd: String) -> Bool {
        let (local, ref) = Manifest.resolve(path: path)
        if let local { dispatchOpen(local, cmd: cmd); return true }
        guard let remote = ref?.remote else { return false }
        let dir = Manifest.dir + "/projects", name = Manifest.cloneName(remote)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let wc = frontWindow() ?? newWindow(withTab: false)
        wc.addTab(TabOptions(cwd: dir, cmd: "git clone \(shellQuote(remote)) \(shellQuote(name)) && cd \(shellQuote(name)) && \(Agent(rawValue: cmd)?.launchCommand() ?? cmd)",
                             title: name, restoreCmd: Agent(rawValue: cmd)?.restoreCommand ?? cmd))
        return true
    }

    // ─── Agents: one CLI per tab, or several debating the same task (knife-debate.sh) ───

    private var debateScript: String { Bundle.main.path(forResource: "knife-debate", ofType: "sh") ?? "" }

    /// The tab a set of agents runs in `dir`: one agent is its own interactive CLI; two or more is a prompt loop that
    /// sends every prompt to all of them (they debate it, then the lead applies it); none is a plain shell.
    private func agentOptions(_ agents: [Agent], in dir: String, mode: TeamMode = .auto) -> TabOptions {
        let name = (dir as NSString).lastPathComponent
        if agents.isEmpty { return TabOptions(cwd: dir, title: name) }
        if agents.count == 1, let a = agents.first {
            let cmd = a.launchCommand()
            let res = a == .claude ? ClaudeAccounts.shared.restoreCommand() : a.restoreCommand
            return TabOptions(cwd: dir, cmd: cmd, title: "\(name) · \(a.rawValue)", restoreCmd: res)
        }
        let list = agents.map(\.rawValue).joined(separator: ",")
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let debateDir = Manifest.dir + "/debates/open-\(stamp)"
        let launchDir = Manifest.dir + "/launch"
        let launchFile = launchDir + "/tab-open-\(stamp).sh"
        var body = "#!/bin/bash\nexport KNIFE_MODE=\(mode.rawValue)\nexport KNIFE_DEBATE_DIR=\(shellQuote(debateDir))\n"
        body += "exec bash \(shellQuote(debateScript)) \(shellQuote(list))\n"
        try? FileManager.default.createDirectory(atPath: launchDir, withIntermediateDirectories: true)
        try? body.write(toFile: launchFile, atomically: true, encoding: .utf8)
        let cmd = "bash \(shellQuote(launchFile))"
        return TabOptions(cwd: dir, cmd: cmd, title: "\(name) · \(list)", restoreCmd: cmd)
    }

    func openAgents(_ agents: [Agent], in dir: String, mode: TeamMode = .auto) {
        guard !agents.isEmpty else { return }
        Projects.touch(dir)
        var opts = agentOptions(agents, in: dir, mode: mode)
        opts.lastActivity = Date() // opened to work in: it lands under active, not dormant (TabTier)
        (frontWindow() ?? newWindow(withTab: false)).addTab(opts)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The tab's agent menu: toggle `agent` in this tab's set. The tab itself is never replaced — the running
    /// agent is stopped and the new one starts in the same terminal, so scrollback and history stay.
    func toggleAgent(_ agent: Agent, in tab: TabModel) {
        var set = tab.agents
        if let i = set.firstIndex(of: agent) { set.remove(at: i) } else { set.append(agent) }
        if tab.working {
            let a = NSAlert(); a.messageText = "This tab is busy"
            a.informativeText = "Changing the agent stops what it is doing. The conversation and everything on screen stay in this tab."
            a.addButton(withTitle: "Change"); a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        restart(tab, with: set)
    }

    /// Debate ⇄ work together for this tab. With two or more agents the loop restarts in place in the new mode;
    /// with fewer it is remembered for when another agent is added.
    func setMode(_ mode: TeamMode, in tab: TabModel) {
        guard tab.mode != mode else { return }
        tab.mode = mode
        if tab.agents.count > 1 { restart(tab, with: tab.agents) }
    }

    private func restart(_ tab: TabModel, with agents: [Agent]) {
        let (cmd, restore) = agentCommand(agents, for: tab)
        tab.switchAgents(to: agents, command: cmd, restore: restore)
    }

    /// What a set of agents runs in an existing tab: one agent resumes its earlier session if this tab had one;
    /// several share the tab's debate history and are pointed at Claude's transcript; none is the plain shell.
    private func agentCommand(_ agents: [Agent], for tab: TabModel) -> (cmd: String?, restore: String?) {
        if agents.isEmpty { return (nil, nil) }
        if agents.count == 1, let a = agents.first {
            if a == .claude, let sid = tab.sessionId, sid.isSessionId {
                return (ClaudeAccounts.resumeCommand(sessionId: sid, filesDir: tab.transcriptPath), ClaudeAccounts.shared.restoreCommand())
            }
            if a == .agy, let cmd = AgyConversation.restoreCommand(conversation: tab.agyConversation) {
                return (cmd, a.restoreCommand)
            }
            if a == .claude {
                return (tab.used.contains(a) ? ClaudeAccounts.shared.restoreCommand() : ClaudeAccounts.shared.launchCommand(),
                        ClaudeAccounts.shared.restoreCommand())
            }
            return (tab.used.contains(a) ? a.restoreCommand : a.launchCommand(), a.restoreCommand)
        }
        // a short command typed into the shell: the environment and long paths live in a launcher file
        let list = agents.map(\.rawValue).joined(separator: ",")
        var body = "#!/bin/bash\nexport KNIFE_MODE=\(tab.mode.rawValue)\nexport KNIFE_DEBATE_DIR=\(shellQuote(Manifest.dir + "/debates/tab-\(tab.id)-\(tab.stamp)"))\n"
        if let t = tab.transcriptPath { body += "export KNIFE_PRIOR=\(shellQuote(t))\n" }
        body += "exec bash \(shellQuote(debateScript)) \(shellQuote(list))\n"
        let dir = Manifest.dir + "/launch", file = dir + "/tab-\(tab.id)-\(tab.stamp).sh"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? body.write(toFile: file, atomically: true, encoding: .utf8)
        let cmd = "bash \(shellQuote(file))"
        return (cmd, cmd)
    }

    /// "Choose Agents…": tick the agents (two or more) and pick debate or work together.
    func chooseAgentsAndOpen(in dir: String, mode: TeamMode = .auto) {
        let box = NSStackView(); box.orientation = .vertical; box.alignment = .leading; box.spacing = 4
        let checks = Agent.allCases.map { a -> NSButton in
            let b = NSButton(checkboxWithTitle: a.label, target: nil, action: nil)
            b.state = a == .claude || a == .codex ? .on : .off; box.addArrangedSubview(b); return b
        }
        let pop = NSPopUpButton(frame: .zero, pullsDown: false)
        pop.addItems(withTitles: TeamMode.allCases.map { "\($0.label) — \($0.blurb)" }); pop.selectItem(at: TeamMode.allCases.firstIndex(of: mode) ?? 0)
        box.addArrangedSubview(pop)
        let alert = NSAlert(); alert.messageText = "Agents in \((dir as NSString).lastPathComponent)"
        alert.informativeText = "Pick two or more agents, and how they work."; alert.accessoryView = box
        alert.addButton(withTitle: "Next"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let picked = zip(Agent.allCases, checks).filter { $0.1.state == .on }.map(\.0)
        guard picked.count > 1 else { NSSound.beep(); return }
        openAgents(picked, in: dir, mode: TeamMode.allCases[max(0, pop.indexOfSelectedItem)])
    }

    /// Turn a folder into a project: git init + private GitHub remote, then claude.
    func adoptFolder(_ dir: String) {
        // A tab whose folder is missing starts in the home directory instead, and
        // `adopt .` there would git-init the home directory and push it to GitHub.
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue,
              (dir as NSString).standardizingPath != NSHomeDirectory() else { return }
        Projects.touch(dir)
        let wc = frontWindow() ?? newWindow(withTab: false)
        wc.addTab(TabOptions(cwd: dir, cmd: "bash \(shellQuote(jobScript)) adopt . && claude",
                             title: (dir as NSString).lastPathComponent, restoreCmd: "claude -c"))
        NSApp.activate(ignoringOtherApps: true)
    }

    // ─── Attention: Claude Code / Codex / agy hooks ping the socket with the tab id ───

    static let workingEvents: Set<String> = ["UserPromptSubmit", "PreToolUse", "PostToolUse", "SubagentStart", "SubagentStop", "TaskCompleted"]
    private var agents: [Int: Int] = [:]     // tab id → live subagent count
    private var mainDone: Set<Int> = []      // saw Stop; only background agents may still run
    private var pendingStop: [Int: DispatchWorkItem] = [:]
    // agy sends no sub-agent hooks: its swarm's state comes from its own db (AgyTitles pass → applyAgyRun)
    private var agyAgents: [Int: Int] = [:]  // tab id → agy sub-agents still running after the main agent stopped
    private var agyHeld: Set<Int> = []       // a Stop's finish held until agy says the conversation is fully idle
    private var agyIdleSeen: Set<Int> = []   // the last pass found it fully idle while the tab showed working
    private var lastHook: [Int: (at: Date, agy: Bool)] = [:] // when the tab's last hook came, and whether agy sent it
    private let stopQuiet: TimeInterval = 2.0

    @discardableResult
    private func handleSocketMessage(_ msg: String) -> String? {
        let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
        // "tab …" → the job overseer driving visible tabs (knife-tab, see knife-job.sh); these reply
        if trimmed.hasPrefix("tab ") { return handleTabCommand(String(trimmed.dropFirst(4))) }
        // "open <dir>" → new tab in <dir> running claude (Finder "Open with Claude" quick action)
        if trimmed.hasPrefix("open ") {
            let dir = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue {
                dispatchOpen(dir, cmd: "claude")
                NSApp.activate(ignoringOtherApps: true)
                frontWindow()?.window?.makeKeyAndOrderFront(nil)
            }
            return nil
        }
        // "adopt <dir>" → git init + remote + claude tab; "alert <tab> <msg>" → attention + push (job runner)
        // "forward <machine> <text>" → the job runner routed a request to a project that runs on another Mac
        if trimmed.hasPrefix("forward ") {
            let parts = trimmed.dropFirst(8).split(separator: " ", maxSplits: 1)
            if parts.count == 2 { sync?.forward(to: String(parts[0]), path: CloudSync.jobPrefix + String(parts[1])) }
            return nil
        }
        if trimmed.hasPrefix("adopt ") {
            adoptFolder(String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines))
            return nil
        }
        if trimmed.hasPrefix("alert ") {
            let parts = trimmed.dropFirst(6).split(separator: " ", maxSplits: 1)
            guard let id = parts.first.flatMap({ Int($0) }), parts.count == 2 else { return nil }
            if let tab = tabById[id] { tab.working = false; markAttention(tab, fromBell: false) }
            chime()
            sync?.publishAlert(tabTitle: tabById[id]?.alertTitle ?? "job", message: String(parts[1]), tabId: id)
            return nil
        }
        // "status <tab> <json>" → Claude Code's status line payload (~/.claude/statusline.sh), for the usage panel
        if trimmed.hasPrefix("status ") {
            let parts = trimmed.split(separator: " ", maxSplits: 2)
            if parts.count == 3, let id = Int(parts[1]), tabById[id] != nil { UsageStore.shared.take(tab: id, String(parts[2])) }
            return nil
        }
        guard let sp = trimmed.firstIndex(where: { $0 == " " || $0 == "\n" }) ?? (Int(trimmed) != nil ? trimmed.endIndex : nil),
              let id = Int(trimmed[trimmed.startIndex..<sp]) else { return nil }
        // No such tab: one closed since, or a KNIFE_TAB from an earlier launch in a process that outlived it.
        // Nothing to light, and no chime or alert for a turn no tab here runs.
        guard tabById[id] != nil else { return nil }
        Perf.hooks &+= 1
        var type = "stop"
        var hook: [String: Any] = [:]
        let rest = sp < trimmed.endIndex ? String(trimmed[trimmed.index(after: sp)...]) : ""
        if let data = rest.data(using: .utf8),
           let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            lastHook[id] = (Date(), j["hookEventName"] != nil)
            if j["hookEventName"] != nil, tabById[id] != nil { agyHookLanded(id) } // agy's own shape: its title may have moved
            guard let h = AgentHook.normalized(j) else { return nil } // agy's payloads in Claude's shape; nil: an event we don't use
            hook = h
            type = (h["notification_type"] as? String) ?? (h["hook_event_name"] as? String) ?? type
        }
        if let tab = tabById[id] { // this tab's own transcript, so its chat never shows a sibling tab's session
            if type == "SessionEnd" { tab.transcriptPath = nil }
            else if let p = hook["transcript_path"] as? String, !p.isEmpty { tab.transcriptPath = p }
            // remember which conversation lives in this tab so a relaunch can --resume it; a claude tab,
            // or a plain shell that ran `claude` — restoreCommand checks claude is still running. Not
            // while the tab runs another agent: the SessionEnd of the claude it just switched away from
            // must not forget the session that switching back to Claude resumes.
            if tab.agents.isEmpty || tab.agents == [.claude], let sid = hook["session_id"] as? String, sid.isSessionId {
                let next: String? = type == "SessionEnd" ? nil : sid
                if tab.sessionId != next { tab.sessionId = next; saveSessionSoon() }
            }
            PromptRails.shared.hookFired(tab) // the transcript moved: the rail reads it again
        }
        if type == "SessionStart" { // hooked only to learn the new transcript (/clear, resume) and where the session lives
            if let c = hook["cwd"] as? String, !c.isEmpty { tabById[id]?.sessionCwd = c }
            return nil
        }
        let asking = hook["hook_event_name"] as? String == "PreToolUse" && hook["tool_name"] as? String == "AskUserQuestion"
        if let tab = tabById[id] { // a question is up from its PreToolUse until any non-notification event
            if asking { tab.askStarted() }
            else if hook["hook_event_name"] as? String != "Notification" { tab.askEnded() }
        }
        attention(id: id, type: type, hook: hook)
        if asking { tabById[id]?.moveWorkStatus(.needsYou) } // after attention: the question wins over its own working hook
        if !Instance.isSecondary { ChiefClient.shared.notifyHook(tabId: id, type: type) }
        return nil
    }

    /// Overseer & Chief primitives — the same things a person does with a tab:
    ///   list                       JSON array of open tabs with join keys & status
    ///   focused                    JSON {"tabId": <Int|null>, "appActive": <Bool>}
    ///   focus <id>                 activate tab, clear board/tasks/chief, bring window forward
    ///   open-agent <json>          {"runtime":"claude"|"agy"|"codex","dir":"...","resumeId"?,"claudeConfigDir"?,"activate"?:false}
    ///   close <id>                 close a tab cleanly
    ///   open <dir> / shell <dir>   new tab in <dir> running claude / a plain shell → its id
    ///   type <id> <text>           text + ⏎ (paste-style, like the phone)
    ///   key <id> <keys…>           enter esc tab shift-tab space backspace up/down/left/right ctrl-<a-z> or a character
    ///   read <id>                  the rendered screen, plain text
    ///   links <id>                 what is underlined as a link: "row col url[:line]" per span
    ///   status <id>                working | attention | idle | gone
    ///   echo <id> <text>           print a line on the tab's screen (the overseer's log, no tty needed)
    private func handleTabCommand(_ cmd: String) -> String {
        let parts = cmd.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        let verb = parts.first ?? ""
        if verb == "list" {
            let activeId = frontWindow()?.activeId
            let appActive = NSApp.isActive
            let items: [[String: Any]] = windows.flatMap(\.tabs).map { tab in
                let st: String = switch tab.status {
                case .idle: "idle"
                case .working: "working"
                case .ready: "ready"
                case .needsInput: "needsInput"
                }
                var row: [String: Any] = [
                    "id": tab.id,
                    "title": tab.title,
                    "repoGroupKey": tab.repoGroup.key,
                    "repoGroupName": tab.repoGroup.name,
                    "shellPid": Int(tab.shellPid),
                    "agents": tab.agents.map(\.rawValue),
                    "status": st,
                    "working": tab.working,
                    "attention": tab.attention,
                    "needsYou": tab.needsYou,
                    "askPending": tab.askPending,
                    "asks": tab.asks,
                    "folder": TabFolders.list[tab.opts.folder]?.name ?? "",
                    "limited": tab.limited,
                    "focused": appActive && tab.id == activeId,
                ]
                if let key = tab.opts.watches { row["watches"] = key } // a project's watcher, not one of its sessions
                if let cwd = tab.currentCwd ?? tab.opts.cwd { row["cwd"] = cwd } else { row["cwd"] = NSNull() }
                if let sid = tab.sessionId { row["sessionId"] = sid } else { row["sessionId"] = NSNull() }
                if let agy = tab.agyConversation { row["agyConversation"] = agy } else { row["agyConversation"] = NSNull() }
                if let tp = tab.transcriptPath { row["transcriptPath"] = tp } else { row["transcriptPath"] = NSNull() }
                if let act = tab.activity { row["activity"] = act } else { row["activity"] = NSNull() }
                if let la = tab.lastActivity { row["lastActivityMs"] = Int64(la.timeIntervalSince1970 * 1000) } else { row["lastActivityMs"] = NSNull() }
                return row
            }
            guard let data = try? JSONSerialization.data(withJSONObject: items),
                  let str = String(data: data, encoding: .utf8) else { return "[]" }
            return str
        }
        if verb == "focused" {
            let activeId = frontWindow()?.activeId
            let payload: [String: Any] = [
                "tabId": activeId as Any? ?? NSNull(),
                "appActive": NSApp.isActive,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let str = String(data: data, encoding: .utf8) else { return "{\"tabId\":null,\"appActive\":false}" }
            return str
        }
        if verb == "open-agent" {
            let jsonStr = String(cmd.dropFirst("open-agent".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rtRaw = obj["runtime"] as? String,
                  let dirRaw = obj["dir"] as? String else { return "error: invalid open-agent json" }
            let dir = (dirRaw as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
                return "error: no such directory"
            }
            let resumeId = obj["resumeId"] as? String
            let claudeConfigDir = obj["claudeConfigDir"] as? String
            let activate = (obj["activate"] as? Bool) ?? false

            let launchCmd: String
            let restoreCmd: String
            switch rtRaw {
            case "claude":
                if let resumeId, !resumeId.isEmpty {
                    launchCmd = ClaudeAccounts.resumeCommand(sessionId: resumeId, filesDir: claudeConfigDir)
                    restoreCmd = launchCmd
                } else {
                    launchCmd = ClaudeAccounts.shared.launchCommand()
                    restoreCmd = ClaudeAccounts.shared.restoreCommand()
                }
            case "agy":
                if let resumeId, !resumeId.isEmpty {
                    launchCmd = "agy --conversation \(resumeId)"
                    restoreCmd = launchCmd
                } else {
                    launchCmd = Agent.agy.launchCommand()
                    restoreCmd = Agent.agy.restoreCommand
                }
            case "codex":
                if let resumeId, !resumeId.isEmpty {
                    launchCmd = "codex resume \(resumeId)"
                    restoreCmd = launchCmd
                } else {
                    launchCmd = Agent.codex.launchCommand()
                    restoreCmd = Agent.codex.restoreCommand
                }
            default:
                return "error: unknown runtime \(rtRaw)"
            }
            Projects.touch(dir)
            let wc = frontWindow() ?? newWindow(withTab: false)
            let tab = wc.addTab(
                TabOptions(cwd: dir, cmd: launchCmd, title: (dir as NSString).lastPathComponent,
                           restoreCmd: restoreCmd, lastActivity: Date()),
                activateIt: activate
            )
            if activate {
                NSApp.activate(ignoringOtherApps: true)
                wc.window?.makeKeyAndOrderFront(nil)
            }
            return String(tab.id)
        }
        if verb == "open" || verb == "shell" {
            let dir = ((parts.dropFirst().joined(separator: " ")) as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return "error: no such directory" }
            Projects.touch(dir)
            let wc = frontWindow() ?? newWindow(withTab: false)
            let tab = wc.addTab(TabOptions(cwd: dir, cmd: verb == "open" ? "claude" + NewTabs.flags(.claude) : nil,
                                           title: (dir as NSString).lastPathComponent,
                                           restoreCmd: verb == "open" ? "claude -c" : nil))
            NSApp.activate(ignoringOtherApps: true)
            return String(tab.id)
        }
        guard parts.count >= 2, let id = Int(parts[1]) else { return "error: usage" }
        guard let tab = tabById[id] else { return verb == "status" ? "gone" : "error: no tab \(id)" }
        let arg = parts.count > 2 ? parts[2] : ""
        switch verb {
        case "focus":
            reveal(tab)
            NSApp.activate(ignoringOtherApps: true)
            return "ok"
        case "close":
            owner[id]?.closeTab(id)
            return "ok"
        case "type":
            if tab.working { tab.working = false }; if tab.attention { tab.attention = false }
            tab.limited = false; tabStateChanged(tab)   // like a keypress: stale "waiting" cleared
            tab.whenAgentUp { tab.view.typeLine(arg) }
            return "ok"
        case "key":   // one or more keys, space-separated, ~150 ms apart (menus need the gap)
            let keys = ["enter": "\r", "esc": "\u{1b}", "tab": "\t", "shift-tab": "\u{1b}[Z", "space": " ",
                        "backspace": "\u{7f}", "up": "\u{1b}[A", "down": "\u{1b}[B", "left": "\u{1b}[D", "right": "\u{1b}[C"]
            var seqs: [String] = []
            for k in arg.split(separator: " ").map(String.init) {
                if let s = keys[k] { seqs.append(s) }
                else if k.hasPrefix("ctrl-"), k.count == 6, let a = k.last?.asciiValue, a >= 97, a <= 122 { seqs.append(String(UnicodeScalar(a - 96))) }
                else if k.count == 1 { seqs.append(k) }
                else { return "error: unknown key \(k)" }
            }
            if tab.working { tab.working = false }; if tab.attention { tab.attention = false }
            tab.limited = false; tabStateChanged(tab)
            tab.whenAgentUp { tab.view.press(seqs) }
            return "ok"
        case "read": return tab.view.plainScreen()
        case "links": return tab.view.linkSummary()
        case "echo": tab.view.feed(text: "\r\n" + arg); return "ok"
        case "status": return tab.limited ? "limit" : tab.working ? "working" : tab.attention ? "attention" : "idle"
        default: return "error: unknown command"
        }
    }

    /// Ported from the Electron main process: working events animate; a Stop
    /// only chimes when no sub-agents are live, after a short quiet window.
    func attention(id: Int, type: String, hook: [String: Any] = [:]) {
        defer { settleBackground(id) }
        let tab = tabById[id]
        if type == "idle_prompt", tab?.opts.watches != nil { return } // a watcher between looks is waiting on the tabs, not on you
        tab?.needsYou = type == "permission_prompt" || type == "elicitation_dialog"
        tab?.lastActivity = Date()
        if type == "StopFailure" { tab?.limited = hook["error"] as? String == "rate_limit" }
        else if type != "idle_prompt" { tab?.limited = false }   // the idle nag after it is no new turn
        if Self.workingEvents.contains(type) {
            pendingStop[id]?.cancel(); pendingStop.removeValue(forKey: id)
            switch type {
            case "UserPromptSubmit":
                agents[id] = 0; mainDone.remove(id); clearAgy(id) // fresh turn: recover from drift
                if let p = hook["prompt"] as? String, !p.isEmpty { tab?.lastPrompt = p }
                tab?.activity = nil
            case "PreToolUse", "PostToolUse":
                mainDone.remove(id) // main loop active again (e.g. re-invoked after a task)
                if type == "PreToolUse", let n = hook["tool_name"] as? String {
                    tab?.activity = ChatTranscript.toolLabel(n, hook["tool_input"] as? [String: Any])
                }
            case "SubagentStart":
                agents[id] = (agents[id] ?? 0) + 1
            case "SubagentStop":
                agents[id] = max(0, (agents[id] ?? 0) - 1)
                if mainDone.contains(id) && (agents[id] ?? 0) == 0 {
                    scheduleStopFinish(id: id) // last background agent done after Stop: now finish
                    return
                }
            case "TaskCompleted":
                if mainDone.contains(id) { return } // don't resurrect the dot after Stop
            default: break
            }
            if let tab {
                if tab.asks { tab.asks = false }
                if tab.status != .working { tab.status = .working } // every tool call of every agent: publish only a change
                tab.moveWorkStatus(.turnStarted)
                if !tab.working {
                    tab.working = true
                    tabStateChanged(tab)
                }
            }
            return
        }
        pendingStop[id]?.cancel(); pendingStop.removeValue(forKey: id)
        if type == "Stop" {
            tab?.lastReply = hook["last_assistant_message"] as? String
            mainDone.insert(id)
            if hook["fully_idle"] as? Bool == false { // agy's swarm still runs: finish when agy's db says it's done
                agyHeld.insert(id)
                if (agyAgents[id] ?? 0) == 0 { agyAgents[id] = 1 }
                return
            }
            if (agents[id] ?? 0) > 0 { return } // background agents still running: finish on last SubagentStop
            scheduleStopFinish(id: id)
            return
        }
        if let tab, tab.working { tab.working = false; tabStateChanged(tab) }
        if type == "SessionEnd" { agents.removeValue(forKey: id); mainDone.remove(id); clearAgy(id); return }
        // the nag a minute after a finished turn says nothing new: the tab stays done, or asking, or looked at
        if let tab, type != "idle_prompt" || (tab.status != .ready && tab.status != .idle) {
            if tab.status != .needsInput { tab.status = .needsInput }
            if let e = WorkStatus.Event.attention(type) { tab.moveWorkStatus(e) } // not the idle nag: review stays
            markAttention(tab, fromBell: false)
        }
        chime(needsYou: tab?.needsYou == true)
        // StopFailure: an API error ended the turn instead of a Stop (rate_limit, overloaded, …)
        let failure = (hook["error"] as? String).map { $0 == "rate_limit" ? "hit the usage limit" : "stopped on an API error (\($0))" }
        publishAlert(id: id, type: type, detail: type == "StopFailure" ? failure : hook["message"] as? String)
    }

    /// Everything is done (main agent stopped, no live subagents): after the
    /// quiet window, clear the dot, chime, and publish the alert.
    private func scheduleStopFinish(id: Int) {
        pendingStop[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingStop.removeValue(forKey: id)
            if let tab = self.tabById[id], tab.opts.watches != nil { // a watcher ends a turn each time it has looked: quiet, unless it flags something
                if tab.working { tab.working = false }
                if tab.status != .idle { tab.status = .idle }
                tab.moveWorkStatus(.interrupted)
                self.tabStateChanged(tab)
                self.settleBackground(id)
                return
            }
            if let tab = self.tabById[id] {
                if tab.working { tab.working = false }
                if tab.status != .ready { tab.status = .ready }
                let asking = TurnEnd.asks(tab.lastReply)
                tab.turnEnded(asking: asking)
                tab.moveWorkStatus(asking ? .needsYou : .turnFinished)
                if !asking { SecondLook.at(tab) }
                self.markAttention(tab, fromBell: false)
                self.tabStateChanged(tab)
                Board.shared.turnEnded(tab)
            }
            self.settleBackground(id)
            self.chime()
            self.publishAlert(id: id, type: "Stop", detail: self.tabById[id]?.lastReply)
        }
        pendingStop[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + stopQuiet, execute: work)
    }

    /// `tab.background.agents` follows the hook state above: the live sub-agent count while the
    /// main turn has stopped and some are still running (a Stop that came early), else 0 — so it
    /// clears on UserPromptSubmit, when the last SubagentStop lets the stop finish, and on SessionEnd.
    /// Plus agy's sub-agents, which send no hooks: counted from agy's db (applyAgyRun), kept apart
    /// so a hook can't zero them. Background commands go the moment a turn starts: what runs then is
    /// Claude's to wait on.
    private func settleBackground(_ id: Int) {
        guard let tab = tabById[id] else { return }
        var b = tab.background
        b.agents = (mainDone.contains(id) ? agents[id] ?? 0 : 0) + (agyAgents[id] ?? 0)
        if b != tab.background { tab.background = b }
        if !tab.background.commands.isEmpty, !betweenTurns(tab) { tab.background.commands = [] }
    }

    // ─── agy tabs: named from agy's own conversation titles (AgyTitles) ───

    /// One pass over the agy tabs among `only` (every tab when nil): which conversation each has open and agy's
    /// title for it, read off the main thread, applied here only where something changed. A tab running
    /// another agent, or several (a debate), is left alone. `then` runs on the main thread once the results are
    /// in, or at once when there's no tab to look at, so the timer's save sees fresh conversations.
    func refreshAgyTitles(only: Set<Int>? = nil, then: (() -> Void)? = nil) {
        var shells: [Int: pid_t] = [:]
        for tab in tabById.values where only?.contains(tab.id) ?? true {
            if agyEligible(tab), tab.shellPid > 0 { shells[tab.id] = tab.shellPid }
        }
        guard !shells.isEmpty else { then?(); return }
        guard !agyScanning else { agyAgain = true; then?(); return }
        agyScanning = true
        let pids = Set(shells.values)
        Task.detached(priority: .utility) {
            let pass = AgyTitles.pass(shells: pids)  // nothing past the process walk unless an agy runs under one of them
            await MainActor.run {
                let app = AppModel.shared
                app.agyScanning = false
                app.applyAgy(pass, shells: shells)
                then?()
                if app.agyAgain { app.agyAgain = false; app.refreshAgyTitles() }
            }
        }
    }

    private func agyEligible(_ tab: TabModel) -> Bool {
        tab.opts.guest == nil && (tab.agents.isEmpty || tab.agents == [.agy])
    }

    private func applyAgy(_ pass: AgyTitles.Pass, shells: [Int: pid_t]) {
        if pass.dbRead, pass.dbError != agyDBError {   // a line when it starts or stops failing, not every 15 s
            SessionLog.log(pass.dbError.map { "agy titles: can't read agy's conversation summaries, agy tabs keep their names: \($0)" }
                           ?? "agy titles: agy's conversation summaries read again")
            agyDBError = pass.dbError
        }
        let byShell = Dictionary(pass.found.map { ($0.parent, $0) }, uniquingKeysWith: { a, _ in a })
        var moved = false
        for (id, pid) in shells {   // a tab that closed, or started another agent, meanwhile is left alone
            guard let tab = tabById[id], tab.shellPid == pid, agyEligible(tab) else { continue }
            if let pick = byShell[pid]?.pick {
                if tab.agyConversation != pick.id {
                    tab.agyConversation = pick.id
                    moved = true
                    sync?.tabStateChanged(tab)
                }
                if let title = pick.title { tab.applyTitle(title) }
            }
            // agy's run state for the tab's conversation; with no agent left under a shell agy last hooked from,
            // nothing of it runs (agy killed mid-turn sends no hook). No row, or can't tell: leave it be.
            let gone = !pass.agentShells.contains(pid) && lastHook[id]?.agy == true
            if let run = byShell[pid]?.pick.flatMap({ pass.rows[$0.id]?.run }) ?? (gone ? .gone : nil) {
                applyAgyRun(run, to: tab)
            }
        }
        if moved { saveSessionSoon() }
    }

    /// One read of agy's run state for a tab (AgyConversation.step): its sub-agent count; a pending finish
    /// held while they run; the held finish released once agy is fully idle, as the last SubagentStop does
    /// for Claude; and a working agy says is long over cleared quietly (no chime, attention or alert).
    private func applyAgyRun(_ run: AgyConversation.Run, to tab: TabModel) {
        let id = tab.id
        let step = AgyConversation.step(run, .init(
            mainDone: mainDone.contains(id), finishPending: pendingStop[id] != nil, held: agyHeld.contains(id),
            working: tab.working || tab.status == .working, idleSeen: agyIdleSeen.contains(id),
            quiet: lastHook[id].map { Date().timeIntervalSince($0.at) } ?? .infinity, lastHookAgy: lastHook[id]?.agy ?? false))
        if step.idleSeen { agyIdleSeen.insert(id) } else { agyIdleSeen.remove(id) }
        if step.subAgents > 0 { agyAgents[id] = step.subAgents } else { agyAgents.removeValue(forKey: id) }
        if step.hold { pendingStop[id]?.cancel(); pendingStop.removeValue(forKey: id); agyHeld.insert(id) }
        if step.finish { agyHeld.remove(id); scheduleStopFinish(id: id) }
        if step.clearStale {
            agyIdleSeen.remove(id)
            if tab.working { tab.working = false }
            if tab.status != .idle { tab.status = .idle }
            if tab.workStatus == .working { tab.moveWorkStatus(.interrupted) }
            tabStateChanged(tab)
            SessionLog.log("agy tab \(id): showed working while agy says its conversation is idle; cleared quietly")
        }
        settleBackground(id)
    }

    /// agy's sub-agent state for a tab, wherever the hook counts are reset (a new turn, SessionEnd, close).
    private func clearAgy(_ id: Int) {
        agyAgents.removeValue(forKey: id); agyHeld.remove(id); agyIdleSeen.remove(id)
    }

    /// An agy hook came from this tab: look again once it has been quiet for a second (a new conversation's
    /// title is written after its first reply, so this is when one shows up).
    private func agyHookLanded(_ id: Int) {
        agySoon[id]?.cancel()
        let w = DispatchWorkItem { [weak self] in
            self?.agySoon[id] = nil
            self?.refreshAgyTitles(only: [id])
        }
        agySoon[id] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }

    // ─── Background commands: what a claude tab's Bash calls left running (BackgroundScan) ───

    /// A claude tab between turns: its Stop has come (ready, or idle / the idle nag after it) and
    /// none of its sub-agents still run. Only then is a Bash wrapper under it background work;
    /// mid-turn it is a command Claude is waiting on. The Stop is required, not just an idle
    /// status: a keypress answering a permission prompt also leaves the tab idle, and the command
    /// it approves is Claude's to wait on. An Esc interrupt sends no Stop, so a background command
    /// left by an interrupted turn shows from the next Stop on.
    private func betweenTurns(_ tab: TabModel) -> Bool {
        guard tab.opts.guest == nil, tab.sessionId != nil, tab.agents.isEmpty || tab.agents == [.claude],
              !tab.working, tab.background.agents == 0, tab.status != .working else { return false }
        return mainDone.contains(tab.id)
    }

    /// Every 5 s while some claude tab is between turns: one pass over the process table off the
    /// main thread (about a millisecond), published to a tab only when its list changed.
    private func scanBackgroundCommands() {
        var shells: [Int: pid_t] = [:]
        for tab in tabById.values {
            if betweenTurns(tab), tab.shellPid > 0 { shells[tab.id] = tab.shellPid }
            else if !tab.background.commands.isEmpty { tab.background.commands = [] }
        }
        guard !shells.isEmpty, !backgroundScanning else { return }
        backgroundScanning = true
        let pids = Set(shells.values)
        Task.detached(priority: .utility) {
            let found = BackgroundScan.commandsByShell(pids)
            await MainActor.run {
                let app = AppModel.shared
                app.backgroundScanning = false
                for (id, pid) in shells {   // a tab that started a turn or closed meanwhile is left alone
                    guard let tab = app.tabById[id], tab.shellPid == pid, app.betweenTurns(tab) else { continue }
                    let now = found[pid] ?? []
                    if tab.background.commands != now { tab.background.commands = now }
                }
            }
        }
    }

    func markAttention(_ tab: TabModel, fromBell: Bool) {
        let wc = owner[tab.id]
        let isVisibleActive = tab.id == wc?.activeId && (wc?.window?.isKeyWindow ?? false) && NSApp.isActive
            && !(wc?.showBoard ?? false) && !(wc?.showChief ?? false) && !UserDefaults.standard.bool(forKey: "tasksView")
        if fromBell && isVisibleActive { return } // a bell in the tab you're looking at is just a bell
        if !isVisibleActive { if !tab.attention { tab.attention = true }; tabStateChanged(tab) }
    }

    func bellRang(in tab: TabModel) {
        if tab.opts.watches != nil { return } // each look ends with one; what matters it flags
        markAttention(tab, fromBell: true)
        // with hooks on, claude rings the bell at the same moments the hooks chime — don't double up
        if !HooksInstaller.installed() { chime() }
    }

    /// Any system sound by name (`defaults write <bundle id> chime Blow`), or
    /// `none` to leave the sound to your own hooks. Defaults to Ping for permission prompts, Glass on Stop.
    /// The footer's alerts button once the hooks are in: silences the chime and nothing else (dots and
    /// phone alerts go on). A sound picked with `defaults write … chime` comes back when it is unmuted.
    static func muteChime(_ mute: Bool, in d: UserDefaults = .standard) {
        if mute {
            if let s = d.string(forKey: "chime"), s != "none" { d.set(s, forKey: "chimeBeforeMute") }
            d.set("none", forKey: "chime")
        } else {
            if let s = d.string(forKey: "chimeBeforeMute") { d.set(s, forKey: "chime") } else { d.removeObject(forKey: "chime") }
            d.removeObject(forKey: "chimeBeforeMute")
        }
    }

    func chime(needsYou: Bool = false) {
        let saved = UserDefaults.standard.string(forKey: "chime")
        if saved == "none" { return }
        let name = saved ?? (needsYou ? "Ping" : "Glass")
        NSSound(contentsOfFile: "/System/Library/Sounds/\(name).aiff", byReference: true)?.play()
    }

    /// The push says what the tab wants: the Notification's text ("Claude needs your permission to
    /// use Bash"), else the last paragraph of claude's reply at Stop, cut to 200 characters.
    private func publishAlert(id: Int, type: String, detail: String? = nil) {
        guard let tab = tabById[id] else { return }
        let gist = Self.gist(detail)
        let msg = gist.isEmpty ? (type == "Stop" ? "ready for input" : "needs attention") : gist
        sync?.publishAlert(tabTitle: tab.alertTitle, message: "\(tab.alertTitle) — \(msg)", tabId: id)
    }

    /// What a reply comes down to: its last paragraph on one line, cut to 200 characters.
    static func gist(_ text: String?) -> String {
        let last = text?.components(separatedBy: "\n\n").last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        let g = (last ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return g.count > 200 ? String(g.prefix(199)) + "…" : g
    }

    func tabStateChanged(_ tab: TabModel) {
        sync?.tabStateChanged(tab)
    }

    // ─── Session persistence (same shape as the Electron session.json) ───

    /// `fixed`: the title is a pinned project name (sidebar tab), not whatever the
    /// shell last set via OSC. Absent in files written before it existed.
    struct SavedTab: Codable { var title: String?; var cwd: String?; var cmd: String?; var active: Bool?; var fixed: Bool?
        var lastActive: Double?    // epoch seconds; restores active vs dormant across relaunches
        var context: String?; var contextPinned: Bool?
        var status: String?       // WorkStatus's rawValue; absent in older files (idle)
        var asks: Bool?           // TabModel.asks; absent in older files (read from the transcript: SecondLook.backfill)
        var folder: String?; var placed: Bool?   // TabOptions.folder and .placed
        var watches: String? }    // TabOptions.watches
    struct SavedWindow: Codable { var bounds: Bounds?; var tabs: [SavedTab]
        struct Bounds: Codable { var x: Double; var y: Double; var width: Double; var height: Double } }
    struct SavedSession: Codable { var windows: [SavedWindow] }

    private var lastSaved: SavedSession?
    // what SessionLog last said, so it writes a line when something changes rather than every 15 s
    private var lastSaveAt: Date?
    private var loggedTabs: String?
    private var loggedStray: [pid_t] = []
    private var loggedMiniAgents: [String] = []
    private var loggedNothingToSave = false
    private var writtenAt: Date?   // session.json's modification date right after this app last wrote it
    private var quitSaved = false  // shutdown() has written the final snapshot; see saveSession

    private var sessionURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Instance.supportFolder + "/session.json")
    }
    private var legacySessionURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("knife-terminal/session.json")
    }

    func saveSessionSoon() {
        debounceTimer?.invalidate()
        debounceTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { _ in
            Task { @MainActor in AppModel.shared.saveSession("change") }
        }
    }

    /// `reason` only labels the SessionLog line: timer, change, quit, window closing.
    func saveSession(_ reason: String = "timer") {
        // The quit save is the last one. shutdown() then hangs up every tab, and the window closing
        // right after would save those dead shells over it: no folder (restore skips the tab) and no
        // claude running (the tab falls back to the command it was opened with, an old --resume).
        // Since tabs got SIGHUP (6fe5fd4) that second save lost most tabs on every quit.
        if quitSaved { SessionLog.log("\(reason): after the quit save, not written"); return }
        // one pass over the process table for every tab: this runs on the main thread on a timer
        let agents = TabModel.agentsByShell(Set(windows.flatMap(\.tabs).map(\.shellPid).filter { $0 > 0 }))
        let saved = windows.compactMap { wc -> SavedWindow? in
            // guest tabs come back through the share, not the session file; a job's own tab has
            // nothing to resume and would return as an empty "job: …" shell on every launch
            let own = wc.tabs.filter { $0.opts.guest == nil && !($0.opts.cwd == Manifest.dir + "/jobs" && $0.opts.restoreCmd == nil) }
            guard !own.isEmpty else { return nil }
            // Keep the sidebar's displayed order so manual group order survives relaunch even
            // after closing a group's first tab. Pure permutation: never drops a tab.
            let pos = Dictionary(uniqueKeysWithValues: wc.sidebarOrder.enumerated().map { ($1.id, $0) })
            let ordered = own.enumerated().sorted { a, b in
                let pa = pos[a.element.id] ?? Int.max, pb = pos[b.element.id] ?? Int.max
                return pa != pb ? pa < pb : a.offset < b.offset
            }.map(\.element)
            let b = wc.window?.frame ?? .zero
            let tabs = ordered.map { t in
                // A tab whose folder was missing when it opened (volume not mounted, Dropbox not
                // synced yet) is sitting in the home directory: keep the folder it belongs to,
                // or the next save forgets the project for good.
                // Only while the shell is still parked there: a folder renamed or deleted under a
                // running tab has a real cwd worth saving.
                let live = t.currentCwd
                let missing = (live == nil || live == NSHomeDirectory())
                    && (t.opts.cwd.map { !FileManager.default.fileExists(atPath: $0) } ?? false)
                let cmd = Self.restoreCommand(for: t, running: agents[t.shellPid])
                // a session resumes only from the folder it started in — under `claude --worktree` that is the worktree, not the shell's folder
                let home = cmd?.hasPrefix("claude --resume ") == true
                    ? t.sessionCwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } : nil
                return SavedTab(title: t.title, cwd: missing ? t.opts.cwd : home ?? live, cmd: cmd,
                         active: t.id == wc.activeId, fixed: t.titleIsFixed,
                         lastActive: t.lastActivity?.timeIntervalSince1970,
                         context: t.context, contextPinned: t.contextPinned ? true : nil,
                         status: t.workStatus.rawValue, asks: t.asks, folder: t.opts.folder, placed: t.opts.placed ? true : nil,
                         watches: t.opts.watches)
            }
            return SavedWindow(bounds: .init(x: b.origin.x, y: b.origin.y, width: b.width, height: b.height), tabs: tabs)
        }
        if !saved.isEmpty { lastSaved = SavedSession(windows: saved) }
        recordSave(reason, saving: !saved.isEmpty)
        guard let session = lastSaved else { return }
        let fm = FileManager.default
        if let writtenAt, let now = (try? fm.attributesOfItem(atPath: sessionURL.path))?[.modificationDate] as? Date, now != writtenAt {
            SessionLog.log("session.json was rewritten by another process at \(SessionLog.time(now)) since this app last saved it")
        }
        do {
            try fm.createDirectory(at: sessionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
            try enc.encode(session).write(to: sessionURL, options: .atomic) // a kill mid-write must not leave half a file
            writtenAt = (try? fm.attributesOfItem(atPath: sessionURL.path))?[.modificationDate] as? Date
        } catch {
            SessionLog.log("\(reason): writing session.json failed: \(error.localizedDescription)")
        }
        let tabs = session.windows.flatMap(\.tabs).map { SessionLog.describe(cwd: $0.cwd, cmd: $0.cmd) }.joined(separator: " · ")
        if tabs != loggedTabs || reason == "quit" || reason == "window closing" {
            SessionLog.log("\(reason): saved \(session.windows.flatMap(\.tabs).count) tabs: \(tabs)")
            loggedTabs = tabs
        }
    }

    /// The SessionLog lines about the save itself rather than what it wrote: a gap since the last save
    /// (the 15 s timer stopped firing, or the Mac slept), a save with no tab to save (session.json then
    /// keeps the last snapshot), and shells this app started that no tab or mini terminal owns.
    private func recordSave(_ reason: String, saving: Bool) {
        let now = Date()
        if let lastSaveAt, now.timeIntervalSince(lastSaveAt) > 60 {
            SessionLog.log("\(reason): no save for \(Int(now.timeIntervalSince(lastSaveAt)))s before this one")
        }
        lastSaveAt = now
        if !saving, !loggedNothingToSave {
            SessionLog.log("\(reason): no tab to save (\(windows.count) windows, \(windows.reduce(0) { $0 + $1.tabs.count }) tabs); session.json keeps the last snapshot")
        }
        loggedNothingToSave = !saving
        let miniShells = minis.compactMap { $0.term.process?.shellPid }.filter { $0 > 0 }
        let known = Set(windows.flatMap(\.tabs).map(\.shellPid) + miniShells)
        let stray = SessionLog.untrackedShells(known: known)
        if stray != loggedStray {
            let agents = TabModel.agentsByShell(Set(stray))
            SessionLog.log(stray.isEmpty ? "every shell has a tab again"
                : "shells with no tab (missing from session.json): " + stray.map { pid in
                    "\(pid) in \(TabModel.cwdOf(pid: pid) ?? "?") running \(agents[pid] ?? "nothing")" }.joined(separator: ", "))
            loggedStray = stray
        }
        // mini terminals (⌘N) are never saved, so an agent running in one doesn't come back after a relaunch
        let miniAgents = TabModel.agentsByShell(Set(miniShells))
        let unsaved = miniShells.filter { miniAgents[$0] != nil }.map { "\(miniAgents[$0]!) in \(TabModel.cwdOf(pid: $0) ?? "?")" }.sorted()
        if unsaved != loggedMiniAgents {
            SessionLog.log(unsaved.isEmpty ? "no agent left in a mini terminal"
                : "agents in mini terminals (never saved, won't come back on relaunch): " + unsaved.joined(separator: ", "))
            loggedMiniAgents = unsaved
        }
    }

    /// What to type into the restored shell so the tab comes back doing what it
    /// was doing. A Claude tab resumes its exact conversation when the hooks
    /// have told us its id; a Claude tab we only know is running (hooks off, or
    /// a session older than the hooks) continues the most recent one in its
    /// cwd; anything else keeps whatever it was opened with.
    /// `running`: the agent found under the tab's shell (`TabModel.agentsByShell`), nil at a prompt.
    static func restoreCommand(for t: TabModel, running: String?) -> String? {
        // agy comes back in the conversation it has open (AgyTitles), not the folder's most recent one (`agy -c`)
        if running == "agy", t.agents.isEmpty || t.agents == [.agy],
           let cmd = AgyConversation.restoreCommand(conversation: t.agyConversation) {
            return cmd
        }
        // another agent typed into a plain shell (agy, codex): the tab was opened with nothing to restore, so
        // it came back as an empty shell. Save that agent's own resume while it runs.
        if running != "claude", t.opts.restoreCmd == nil, let agent = running.flatMap(Agent.init(rawValue:)) {
            return agent.restoreCommand
        }
        // claude's own session only while claude is what the tab runs (or a plain shell someone started it in);
        // another agent or a debate restores with its own command, which switching agents keeps in opts
        guard running == "claude", t.agents.isEmpty || t.agents == [.claude] else { return t.opts.restoreCmd }
        if let sid = t.sessionId {
            return ClaudeAccounts.resumeCommand(sessionId: sid, filesDir: t.transcriptPath)
        }
        return t.opts.restoreCmd ?? "claude -c"
    }

    private func restoreSession() {
        // keep what the last run left behind: this launch's first save replaces session.json within seconds
        let fm = FileManager.default
        let prev = sessionURL.deletingLastPathComponent().appendingPathComponent("session.prev.json")
        if fm.fileExists(atPath: sessionURL.path) {
            try? fm.removeItem(at: prev)
            try? fm.copyItem(at: sessionURL, to: prev)
        }
        var session: SavedSession?
        var from: URL?
        // only the main app inherits the Electron session; a second Knife starts from its own
        for url in Instance.isSecondary ? [sessionURL] : [sessionURL, legacySessionURL] {
            if let data = try? Data(contentsOf: url) {
                // the Electron file may be {windows:[…]} or legacy {tabs:[…]}
                if let s = try? JSONDecoder().decode(SavedSession.self, from: data), !s.windows.isEmpty { session = s; from = url; break }
                if let one = try? JSONDecoder().decode(SavedWindow.self, from: data), !one.tabs.isEmpty {
                    session = SavedSession(windows: [one]); from = url; break
                }
            }
        }
        if let session, let from {
            let written = (try? fm.attributesOfItem(atPath: from.path))?[.modificationDate] as? Date
            let tabs = session.windows.flatMap(\.tabs)
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
            SessionLog.log("launch (\(version)): restoring \(tabs.count) tabs from \(from.path) (written \(SessionLog.time(written))): "
                + tabs.map { SessionLog.describe(cwd: $0.cwd, cmd: $0.cmd) }.joined(separator: " · "))
        } else {
            SessionLog.log("launch: no saved session to restore")
        }
        guard let session, !session.windows.isEmpty else { newWindow(); return }
        // single-window app: every saved window's tabs land in the one window
        var rect: NSRect?
        for w in session.windows {
            guard let b = w.bounds else { continue }
            let r = NSRect(x: b.x, y: b.y, width: b.width, height: b.height)
            if onScreen(r) { rect = r; break }
        }
        let wc = newWindow(bounds: rect, withTab: false)
        var activeTabId: Int?
        for w in session.windows {
            for t in w.tabs where t.cwd != nil {
                let isShellName = t.title?.range(of: "^shell \\d+$", options: .regularExpression) != nil
                let fixed = t.fixed ?? (t.cmd != nil) // older files: only sidebar tabs had a cmd
                let lastActivity = t.lastActive.map(Date.init(timeIntervalSince1970:))
                let title = t.watches == nil ? t.title : Watcher.title(saved: t.title)
                let tab = wc.addTab(TabOptions(cwd: t.cwd, cmd: t.watches == nil ? t.cmd : Watcher.resumed(t.cmd, project: TabGroupID.of(cwd: t.cwd).name),
                                               title: fixed ? title : nil,
                                               shownTitle: isShellName ? nil : title,
                                               context: t.context, contextPinned: t.contextPinned ?? false,
                                               restoreCmd: t.cmd,
                                               deferCmd: TabTier.defersRestore(cmd: t.cmd, lastActivity: lastActivity),
                                               lastActivity: lastActivity,
                                               workStatus: WorkStatus(saved: t.status),
                                               folder: t.folder, placed: t.placed ?? false, asks: t.asks, watches: t.watches),
                                    activateIt: false)
                if t.active == true, activeTabId == nil { activeTabId = tab.id }
            }
        }
        SecondLook.backfill(wc.tabs)
        if wc.tabs.isEmpty { wc.addTab(); wc.defaultTabId = wc.activeId }
        else { wc.activate(activeTabId ?? wc.tabs[0].id) }
    }

    /// Use saved bounds only if a meaningful part would land on a connected display.
    private func onScreen(_ b: NSRect) -> Bool {
        guard b.width > 0, b.height > 0 else { return false }
        return NSScreen.screens.contains { s in
            let a = s.visibleFrame
            let ix = min(b.maxX, a.maxX) - max(b.minX, a.minX)
            let iy = min(b.maxY, a.maxY) - max(b.minY, a.minY)
            return ix >= 120 && iy >= 80
        }
    }
}
