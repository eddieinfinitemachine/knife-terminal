import AppKit
import CloudKit
import KnifeKit
import Sparkle

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let updaterController = SPUStandardUpdaterController(startingUpdater: !Instance.isSecondary, updaterDelegate: nil, userDriverDelegate: nil)

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        AppModel.shared.theme.apply()
        DockIcon.apply()
        AppModel.shared.start()
        LinearIssues.shared.refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Dock click with only mini terminals left: bring the main window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if AppModel.shared.windows.isEmpty { AppModel.shared.newWindow() }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL { AppModel.shared.dispatchOpen(url.path) }
            else { AppModel.shared.dispatchOpen(url.absoluteString) }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        AppModel.shared.checkSocket()
        LinearIssues.shared.refreshIfStale()
        AppModel.shared.prompts.reload() // the file may have been edited by hand
        if let wc = AppModel.shared.frontWindow(), let t = wc.activeTab, t.attention {
            t.seen()
        }
    }

    // ─── CloudKit silent pushes (Input records from the phone) ───

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        if CKNotification(fromRemoteNotificationDictionary: userInfo) != nil {
            AppModel.shared.sync?.remotePushReceived()
            ChiefBridge.shared.pushReceived()
        }
    }

    // Someone's Knife Terminal invited us into a session (collaborative mode)
    func application(_ application: NSApplication, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        Collab.shared.accept(metadata)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NSLog("knife: push registration failed: \(error)")
    }

    // ─── Menu ───

    private func buildMenu() {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Knife Terminal", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        if !Instance.isSecondary { // the second app is built from source (make install-mac-2), not from the appcast
            appMenu.addItem(withTitle: "Check for Updates…", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "").target = updaterController
        }
        appMenu.addItem(withTitle: "Changelog", action: #selector(showChangelog), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        let type = appMenu.addItem(withTitle: "Typography…", action: #selector(toggleTypePanel), keyEquivalent: ",")
        type.keyEquivalentModifierMask = [.command, .option]; type.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Make Default Terminal…", action: #selector(setDefault), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Install Claude Code Alert Hooks…", action: #selector(installHooks), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        let create = appMenu.addItem(withTitle: "New Project…", action: #selector(newProject), keyEquivalent: "n")
        create.keyEquivalentModifierMask = [.command, .shift]; create.target = self
        let pull = appMenu.addItem(withTitle: "Pull Project from GitHub…", action: #selector(pullProject), keyEquivalent: "o")
        pull.keyEquivalentModifierMask = [.command, .shift]; pull.target = self
        appMenu.addItem(withTitle: "New Project from Folder…", action: #selector(adoptFolder), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Knife Terminal", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Knife Terminal", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "Knife Terminal", action: nil, keyEquivalent: "").submenu = appMenu

        let shell = NSMenu(title: "Shell")
        // titled by validateMenuItem: what ⌘T does is set in Settings
        shell.addItem(withTitle: "New Claude Tab", action: #selector(newTab), keyEquivalent: "t").target = self
        let agy = shell.addItem(withTitle: "New Antigravity Tab", action: #selector(newAgyTab), keyEquivalent: "t")
        agy.keyEquivalentModifierMask = [.command, .control]; agy.target = self
        if AgyNYC.available {
            let nyc = shell.addItem(withTitle: "New Antigravity Tab in NYC", action: #selector(newAgyNYCTab), keyEquivalent: "t")
            nyc.keyEquivalentModifierMask = [.command, .control, .option]; nyc.target = self
        }
        let codex = shell.addItem(withTitle: "New Codex Tab", action: #selector(newCodexTab), keyEquivalent: "t")
        codex.keyEquivalentModifierMask = [.command, .control, .shift]; codex.target = self
        let plain = shell.addItem(withTitle: "New Plain Shell", action: #selector(newPlainTab), keyEquivalent: "t")
        plain.keyEquivalentModifierMask = [.command, .option]; plain.target = self
        shell.addItem(withTitle: "New Mini Terminal", action: #selector(newMini), keyEquivalent: "n").target = self
        shell.addItem(withTitle: "Close Tab", action: #selector(closeTab), keyEquivalent: "w").target = self
        shell.addItem(.separator())
        shell.addItem(withTitle: "Invite to Session…", action: #selector(invite), keyEquivalent: "").target = self
        shell.addItem(.separator())
        shell.addItem(withTitle: "Share Everything with Another Mac…", action: #selector(shareZone), keyEquivalent: "").target = self
        shell.addItem(withTitle: "Leave Shared Mac", action: #selector(leaveHostZone), keyEquivalent: "").target = self
        if ChiefBridge.available { // not the second app: it has no iCloud
            shell.addItem(.separator())
            let phone = NSMenu(title: "Chief Phone Requests")
            for (title, role) in [("Off", TalkMachineRole.off), ("This Mac Does the Work", .primary), ("Stand In When the Main Mac Sleeps", .backup)] {
                let item = phone.addItem(withTitle: title, action: #selector(setChiefPhoneRole(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = role.rawValue
            }
            phone.addItem(.separator())
            phone.addItem(withTitle: "", action: #selector(chiefPhoneStatus), keyEquivalent: "").target = self // titled by validateMenuItem
            shell.addItem(withTitle: "Chief Phone Requests", action: nil, keyEquivalent: "").submenu = phone
        }
        main.addItem(withTitle: "Shell", action: nil, keyEquivalent: "").submenu = shell

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(NSMenuItem.separator())
        // Tags are NSTextFinder.Action values: find() hands them to the chat pane's find bar when
        // chat is showing, else to SwiftTerm's TerminalView (it implements performTextFinderAction).
        let find = edit.addItem(withTitle: "Find…", action: #selector(find(_:)), keyEquivalent: "f")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue; find.target = self
        let findNext = edit.addItem(withTitle: "Find Next", action: #selector(find(_:)), keyEquivalent: "g")
        findNext.tag = NSTextFinder.Action.nextMatch.rawValue; findNext.target = self
        let findPrev = edit.addItem(withTitle: "Find Previous", action: #selector(find(_:)), keyEquivalent: "g")
        findPrev.keyEquivalentModifierMask = [.command, .shift]
        findPrev.tag = NSTextFinder.Action.previousMatch.rawValue; findPrev.target = self
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit

        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Toggle Sidebar", action: #selector(toggleSidebar), keyEquivalent: "b").target = self
        view.addItem(withTitle: "Search Projects", action: #selector(focusSearch), keyEquivalent: "k").target = self
        let board = view.addItem(withTitle: "Session Board", action: #selector(toggleBoard), keyEquivalent: "b")
        board.keyEquivalentModifierMask = [.command, .shift]; board.target = self
        let tasks = view.addItem(withTitle: "Task Board", action: #selector(toggleTasks), keyEquivalent: "k")
        tasks.keyEquivalentModifierMask = [.command, .option]; tasks.target = self
        let chief = view.addItem(withTitle: "Chief", action: #selector(toggleChief), keyEquivalent: "m")
        chief.keyEquivalentModifierMask = [.command, .shift]; chief.target = self
        let git = view.addItem(withTitle: "Toggle Git Panel", action: #selector(toggleGitPanel), keyEquivalent: "b")
        git.keyEquivalentModifierMask = [.command, .option]; git.target = self
        let usage = view.addItem(withTitle: "Toggle Usage Panel", action: #selector(toggleUsagePanel), keyEquivalent: "u")
        usage.keyEquivalentModifierMask = [.command, .option]; usage.target = self
        let chat = view.addItem(withTitle: "Toggle Chat View", action: #selector(toggleChatView), keyEquivalent: "c")
        chat.keyEquivalentModifierMask = [.command, .option]; chat.target = self
        view.addItem(.separator())
        let appearance = NSMenu(title: "Appearance")
        for (title, mode) in [("Auto", ThemeMode.auto), ("Light", .light), ("Dark", .dark)] {
            let item = appearance.addItem(withTitle: title, action: #selector(setAppearance(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
        }
        appearance.addItem(.separator())
        let cyc = appearance.addItem(withTitle: "Cycle Appearance", action: #selector(cycleAppearance), keyEquivalent: "t")
        cyc.keyEquivalentModifierMask = [.command, .shift]; cyc.target = self
        view.addItem(withTitle: "Appearance", action: nil, keyEquivalent: "").submenu = appearance
        view.addItem(.separator())
        view.addItem(withTitle: "Bigger Text", action: #selector(biggerText), keyEquivalent: "+").target = self
        let bigger = view.addItem(withTitle: "Bigger Text", action: #selector(biggerText), keyEquivalent: "=")
        bigger.isHidden = true; bigger.allowsKeyEquivalentWhenHidden = true; bigger.target = self // ⌘= without Shift
        view.addItem(withTitle: "Smaller Text", action: #selector(smallerText), keyEquivalent: "-").target = self
        view.addItem(withTitle: "Actual Size", action: #selector(actualSize), keyEquivalent: "0").target = self
        view.addItem(.separator())
        for i in 1...9 {
            let item = view.addItem(withTitle: "Tab \(i)", action: #selector(jumpToTab(_:)), keyEquivalent: "\(i)")
            item.target = self; item.tag = i
        }
        view.addItem(.separator())
        let next = view.addItem(withTitle: "Next Tab", action: #selector(nextTab), keyEquivalent: "]")
        next.keyEquivalentModifierMask = [.command, .shift]; next.target = self
        let prev = view.addItem(withTitle: "Previous Tab", action: #selector(prevTab), keyEquivalent: "[")
        prev.keyEquivalentModifierMask = [.command, .shift]; prev.target = self
        // the tabs you've been to, browser-style; greyed out with nowhere to go (validateMenuItem)
        view.addItem(withTitle: "Back", action: #selector(historyBack), keyEquivalent: "[").target = self
        view.addItem(withTitle: "Forward", action: #selector(historyForward), keyEquivalent: "]").target = self
        view.addItem(.separator())
        // the sidebar's repo groups; no shortcut: the natural ones (⌥⌘←/→) are pane keys in other terminals
        let sortGroups = NSMenu(title: "Sort Tab Groups")
        for mode in TabGroupSort.allCases {
            let item = sortGroups.addItem(withTitle: mode.label, action: #selector(setTabGroupSort(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
        }
        view.addItem(withTitle: "Sort Tab Groups", action: nil, keyEquivalent: "").submenu = sortGroups
        view.addItem(withTitle: "Organize Tabs…", action: #selector(organizeTabs), keyEquivalent: "").target = self
        view.addItem(withTitle: "Undo Organize Tabs", action: #selector(undoOrganizeTabs), keyEquivalent: "").target = self
        view.addItem(withTitle: "Fold All Groups", action: #selector(foldAllGroups), keyEquivalent: "").target = self
        view.addItem(withTitle: "Unfold All Groups", action: #selector(unfoldAllGroups), keyEquivalent: "").target = self
        view.addItem(.separator())
        view.addItem(withTitle: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f").keyEquivalentModifierMask = [.command, .control]
        main.addItem(withTitle: "View", action: nil, keyEquivalent: "").submenu = view

        // this tab's agent: ⌃⌘1–4 the model, ⌥⌘1–5 the effort (⌥⌘0 auto) — same choices as the footer's dropdown
        let session = NSMenu(title: "Session")
        for (i, m) in ChatTranscript.models.enumerated() {
            let item = session.addItem(withTitle: "Model: " + m, action: #selector(agentCommand(_:)), keyEquivalent: "\(i + 1)")
            item.keyEquivalentModifierMask = [.command, .control]; item.target = self; item.representedObject = "/model " + m
        }
        session.addItem(.separator())
        for (i, e) in ChatTranscript.efforts.enumerated() {
            let item = session.addItem(withTitle: "Effort: " + e, action: #selector(agentCommand(_:)), keyEquivalent: e == "auto" ? "0" : "\(i + 1)")
            item.keyEquivalentModifierMask = [.command, .option]; item.target = self; item.representedObject = "/effort " + e
        }
        main.addItem(withTitle: "Session", action: nil, keyEquivalent: "").submenu = session

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = window
        NSApp.windowsMenu = window

        NSApp.mainMenu = main
    }

    private var front: KnifeWindowController? { AppModel.shared.frontWindow() }
    @objc private func showChangelog() { ChangelogWindow.shared.show() }
    @objc private func showSettings() { SettingsWindow.shared.show() }
    @objc private func newProject() { NewProject.ask(.create) }
    @objc private func pullProject() { NewProject.ask(.pull) }
    @objc private func adoptFolder() { NewProject.pickFolder() }

    /// What ⌘T starts: the default agent; Claude while new tabs ask (a shortcut has nowhere to ask).
    private var shortcutAgent: Agent? { NewTabs.agent ?? (NewTabs.start == .ask ? .claude : nil) }
    @objc private func newTab() { openTab(shortcutAgent) }
    @objc private func newAgyTab() { openTab(.agy) }
    @objc private func newAgyNYCTab() { (front ?? AppModel.shared.newWindow(withTab: false)).newAgyNYCTab() }
    @objc private func newCodexTab() { openTab(.codex) }
    @objc private func newPlainTab() { openTab(nil) }
    private func openTab(_ agent: Agent?) {
        if let wc = front { wc.newTab(agent) }
        else if let agent { AppModel.shared.newWindow(withTab: false).newTab(agent) }
        else { AppModel.shared.newWindow() }
    }
    @objc private func newMini() { AppModel.shared.newMiniTerm() }
    @objc private func invite() { if let t = front?.activeTab { Collab.shared.invite(t) } }
    @objc private func shareZone() { Collab.shared.shareZone() }
    @objc private func leaveHostZone() { Collab.shared.leaveHostZone() }
    @objc private func setChiefPhoneRole(_ sender: NSMenuItem) {
        guard let role = (sender.representedObject as? String).flatMap(TalkMachineRole.init) else { return }
        ChiefBridge.shared.set(role)
    }
    @objc private func chiefPhoneStatus() {} // a line to read, always greyed out
    @objc private func closeTab() {
        // ⌘W in a mini popout closes the popout
        if let key = NSApp.keyWindow, let mini = AppModel.shared.minis.first(where: { $0.window == key }) {
            mini.close()
            return
        }
        guard let wc = front, let id = wc.activeId else { return }
        wc.closeTab(id)
    }
    @objc private func toggleSidebar() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "sidebarCollapsed"), forKey: "sidebarCollapsed")
    }
    @objc private func toggleGitPanel() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "gitPanel"), forKey: "gitPanel")
    }
    @objc private func toggleTypePanel() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "typePanel"), forKey: "typePanel")
    }
    @objc private func toggleUsagePanel() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "usagePanel"), forKey: "usagePanel")
    }
    @objc private func toggleChatView() {
        UserDefaults.standard.set(false, forKey: "tasksView")
        front?.showBoard = false
        front?.showChief = false
        if let tab = front?.activeTab, tab.isMultiAgent {
            tab.showRawTerminal.toggle()
        } else {
            UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "chatView"), forKey: "chatView")
        }
    }
    @objc func find(_ sender: NSMenuItem) { // also the footer's find button
        if let wc = front, wc.chatShowing {
            NotificationCenter.default.post(name: .knifeChatFind, object: wc, userInfo: ["action": sender.tag])
        } else {
            NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: sender)
        }
    }
    @objc private func focusSearch() {
        NotificationCenter.default.post(name: .knifeFocusSearch, object: nil)
    }
    @objc private func toggleBoard() {
        UserDefaults.standard.set(false, forKey: "tasksView")
        front?.showChief = false
        front?.showBoard.toggle()
    }
    @objc private func toggleTasks() {
        front?.showBoard = false
        front?.showChief = false
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "tasksView"), forKey: "tasksView")
    }
    @objc private func toggleChief() {
        UserDefaults.standard.set(false, forKey: "tasksView")
        front?.showBoard = false
        front?.showChief.toggle()
    }
    @objc private func jumpToTab(_ sender: NSMenuItem) {
        guard let wc = front else { return }
        let order = wc.sidebarOrder, i = sender.tag - 1
        if i < order.count { wc.activate(order[i].id) }
    }
    @objc private func agentCommand(_ sender: NSMenuItem) {
        guard let tab = front?.activeTab, tab.agent?.codex == false,
              let line = sender.representedObject as? String else { NSSound.beep(); return } // a shell, or Codex: nothing to type
        tab.agentCommand(line)
    }
    @objc private func nextTab() { front?.cycle(1) }
    @objc private func prevTab() { front?.cycle(-1) }
    @objc private func historyBack() { front?.stepHistory(-1) }
    @objc private func historyForward() { front?.stepHistory(1) }
    @objc private func organizeTabs() { front?.organizing = true }
    @objc private func undoOrganizeTabs() { front?.undoOrganize() }
    @objc private func foldAllGroups() { front?.foldAllTabGroups() }
    @objc private func unfoldAllGroups() { front?.unfoldAllTabGroups() }
    @objc private func setTabGroupSort(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = TabGroupSort(rawValue: raw) else { return }
        AppModel.shared.setTabGroupSort(mode)
    }
    @objc private func setDefault() { DefaultTerminal.register() }
    @objc private func installHooks() { _ = HooksInstaller.install() }

    @objc private func setAppearance(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ThemeMode(rawValue: raw) else { return }
        AppModel.shared.theme.mode = mode
    }
    @objc private func cycleAppearance() { AppModel.shared.theme.cycle() }
    @objc private func biggerText() { AppModel.shared.theme.stepTextSize(1) }
    @objc private func smallerText() { AppModel.shared.theme.stepTextSize(-1) }
    @objc private func actualSize() { AppModel.shared.theme.textSize = ThemeManager.defaultTextSize }

    // Checkmark the active appearance mode; say what ⌘T will open; grey out text size at either end of its range.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(newTab) {
            item.title = "New \(shortcutAgent.map { $0 == .agy ? "Antigravity" : $0.label } ?? "Shell") Tab"
        }
        if item.action == #selector(setAppearance(_:)), let raw = item.representedObject as? String {
            item.state = AppModel.shared.theme.mode.rawValue == raw ? .on : .off
        }
        if item.action == #selector(setTabGroupSort(_:)), let raw = item.representedObject as? String {
            item.state = TabGroups.sort.rawValue == raw ? .on : .off
        }
        if item.action == #selector(setChiefPhoneRole(_:)) {
            item.state = ChiefBridge.role.rawValue == item.representedObject as? String ? .on : .off
        }
        if item.action == #selector(chiefPhoneStatus) {
            item.title = ChiefBridge.role == .off ? "Not Taking Requests" : ChiefBridge.shared.status.line
            return false
        }
        if item.action == #selector(undoOrganizeTabs) { return front?.organizeUndo != nil }
        if item.action == #selector(historyBack) { return front?.canStepHistory(-1) ?? false }
        if item.action == #selector(historyForward) { return front?.canStepHistory(1) ?? false }
        let size = AppModel.shared.theme.textSize, sizes = ThemeManager.textSizes
        if item.action == #selector(biggerText) { return size < sizes.upperBound }
        if item.action == #selector(smallerText) { return size > sizes.lowerBound }
        return true
    }
}
