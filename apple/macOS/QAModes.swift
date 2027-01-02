import AppKit
import SwiftUI
import KnifeKit

// ─── `--qa`: exercise the board's real views and the real recap call without the app ───
// main.swift hands over before the app delegate exists, so none of this starts a socket, reads or
// writes session.json, shows a window, or activates: the policy is .prohibited and the one window
// is never ordered in. AppModel.shared is touched only for its ThemeManager (ui() and the faces
// read it); its init only reads files and UserDefaults. To see another style, pass the defaults key
// as an argument (`-userStyle house`): that's the process's argument domain, nothing is written.
//
//   Knife Terminal --qa board <out.png> [--width N] [--height N] [--dark|--light] [--scale S]
//   Knife Terminal --qa chief <out.png> [--state S] [--project] [--tabs] [--width N] [--height N] [--dark|--light] [--scale S]
//       S: empty, writing, busy (the default), asks, watching, slow, off, stuck, problem, combined, folder, live, history
//   Knife Terminal --qa folders <out.png> [--width N] [--dark|--light] [--scale S]   (the sidebar's folder rows, the bottom bar's chief)
//   Knife Terminal --qa rows <out.png> [--width N] [--dark|--light] [--scale S] -userStyle zach
//   Knife Terminal --qa usage <out.png> [--live] [--width N] [--dark|--light] [--scale S]
//   Knife Terminal --qa recap <transcript.jsonl>
//   Knife Terminal --qa new-project <out.png> [--live] [--query Q] [--dark|--light]   (the sidebar button and both sheets)
//   Knife Terminal --qa type <out.png> [--custom] [--contrast] [--projects] [--emoji] [--clicks] [--dark|--light]   (sidebar, tab rows, a terminal, the typography panel)
//   Knife Terminal --qa changelog <out.png> [--person NAME] [--dark|--light]   (this build's own history)
//   Knife Terminal --qa sticky <out.png> [--replay raw.bytes --prompt "text"] [--width N] [--height N] [--dark|--light]   (the pinned prompt; clicks it too)
//   Knife Terminal --qa linear <out.png> [--dark|--light]   (Linear issues under the pointer, made up: no key, no network)
//   Knife Terminal --qa agy-titles     (AgyTitles.swift: every running agy's conversation and title)
//   Knife Terminal --qa chief-bridge   (a phone, two Macs and two stand-in Chiefs, in memory: no iCloud, no daemon)

@MainActor
enum QAModes {
    static func run(_ args: [String]) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let rest = Array(args.drop { $0 != "--qa" }.dropFirst())
        switch rest.first {
        case "board"?: exit(board(Array(rest.dropFirst())))
        case "chief"?: exit(chief(Array(rest.dropFirst())))
        case "folders"?: exit(folders(Array(rest.dropFirst())))
        case "rows"?: exit(rows(Array(rest.dropFirst())))
        case "team"?: exit(team(Array(rest.dropFirst())))
        case "usage"?: exit(usage(Array(rest.dropFirst())))
        case "recap"?: exit(recap(Array(rest.dropFirst())))
        case "agy-titles"?: exit(AgyTitles.qa())
        case "type"?: exit(typography(Array(rest.dropFirst())))
        case "changelog"?: exit(changelog(Array(rest.dropFirst())))
        case "sticky"?: exit(sticky(Array(rest.dropFirst())))
        case "linear"?: exit(linear(Array(rest.dropFirst())))
        case "new-project"?: exit(newProject(Array(rest.dropFirst())))
        case "chief-bridge"?: exit(chiefBridge())
        case "new-tabs"?: exit(newTabs(Array(rest.dropFirst())))
        case "tab-folders"?: exit(tabFolders(Array(rest.dropFirst())))
        default:
            print("usage: --qa board <out.png> [--width N] [--height N] [--dark|--light] [--scale S]\n       --qa chief <out.png> [--state S] [--project] [--tabs] [--width N] [--height N] [--dark|--light] [--scale S]\n       --qa folders <out.png> [--width N] [--dark|--light] [--scale S]\n       --qa rows <out.png> [--width N] [--dark|--light] [--scale S] -userStyle zach\n       --qa recap <transcript.jsonl>\n       --qa new-project <out.png> [--live] [--query Q] [--dark|--light]\n       --qa type <out.png> [--custom] [--contrast] [--projects] [--emoji] [--clicks] [--dark|--light]\n       --qa changelog <out.png> [--person NAME] [--dark|--light]\n       --qa linear <out.png> [--dark|--light]\n       --qa agy-titles\n       --qa chief-bridge\n       --qa new-tabs <out.png> [--pick <agent> <model> <effort>] [--menu] [--dark|--light] [-newTabStart S] (a pick needs CFFIXED_USER_HOME)\n       --qa tab-folders <out.png> [--folded] [--quiet] [--menus] [--sheet [--live]] [--check] [--dark|--light] (needs CFFIXED_USER_HOME)")
            exit(2)
        }
    }

    private static func value(_ flag: String, in args: [String]) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    // ─── chief-bridge ───

    private static func chiefBridge() -> Int32 {
        final class Box: @unchecked Sendable { var ok = false }
        let box = Box(), done = DispatchSemaphore(value: 0)
        Task.detached { box.ok = await ChiefRehearsal.run { print($0) }; done.signal() }
        done.wait()
        return box.ok ? 0 : 1
    }

    // ─── chief ───

    private static func chief(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa chief: give an output .png path"); return 2 }
        guard let state = QAChief.State(rawValue: value("--state", in: args) ?? "busy") else {
            print("qa chief: --state is one of " + QAChief.State.allCases.map(\.rawValue).joined(separator: ", ")); return 2
        }
        let width = value("--width", in: args).flatMap(Double.init) ?? 1100
        let height = value("--height", in: args).flatMap(Double.init) ?? 900
        let scale = value("--scale", in: args).flatMap(Double.init) ?? 1
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let theme = AppModel.shared.theme
        print("qa chief: \(state.rawValue), style \(theme.user.id), isDark \(theme.isDark), scale \(scale)")

        let size = NSSize(width: width, height: height)
        let host = NSHostingView(rootView: QAChief(state: state, project: args.contains("--project"), tabs: args.contains("--tabs"))
            .environment(\.boardScale, scale).frame(width: size.width, height: size.height))
        return snapshot(host, size: size, to: out, label: "qa chief")
    }

    // ─── folders ───

    /// The sidebar's folder rows in every state, a tab row between them for the columns, and the bottom bar's button.
    private static func folders(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa folders: give an output .png path"); return 2 }
        let width = value("--width", in: args).flatMap(Double.init) ?? 300
        let scale = value("--scale", in: args).flatMap(Double.init) ?? 1
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let theme = AppModel.shared.theme, paper = Color(nsColor: theme.nsColor(theme.current.background))
        print("qa folders: style \(theme.user.id), isDark \(theme.isDark), scale \(scale)")
        let tab = TabModel(id: 990_100, opts: TabOptions(cwd: NSHomeDirectory(), title: "Siri todo integration", lastActivity: Date(), workStatus: .working))
        tab.working = true
        defer { tab.terminate() }
        let ask = ChiefFolderNote(words: "1 needs you", needsYou: true), working = ChiefFolderNote(words: "working", needsYou: false)
        let long = "infinite-machine-sourcing-dashboard-and-suppliers"
        typealias Row = (name: String, folded: Bool, hovered: Bool, selected: Bool, note: ChiefFolderNote?, chief: Bool)
        let rows: [Row] = [
            ("nothing", false, false, false, nil, true), ("hovered", false, true, false, nil, true),
            ("folded", true, false, false, nil, true), ("selected", false, false, true, nil, true),
            ("needs-you", false, false, false, ask, true), ("needs-you-hovered", false, true, false, ask, true),
            ("needs-you-folded", true, false, true, ask, true), ("working", false, false, false, working, true),
            ("failed", false, false, false, .init(words: "failed", needsYou: false), true),
            (long, false, false, false, nil, true), (long, true, true, false, ask, true), ("shells", false, true, false, nil, false),
        ]
        let content = VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                FolderRow(name: r.name, emoji: theme.user.emoticons && theme.user.rightTitles ? "🧍" : nil, count: 3, folded: r.folded, hovered: r.hovered,
                          open: r.chief ? {} : nil, selected: r.selected, note: r.note, indent: 0, fold: {}) {
                    if theme.user.zachDots { ZachDotColumn { if r.folded { ZachDot(dot: .working) } } }
                } plus: { EmptyView() }
                if theme.user.rightTitles, r.name == "nothing" { ZachTabRow(tab: tab, active: false, activate: {}, close: {}, rename: {}) }
            }
            HStack(spacing: -1) {
                ChiefFootButton(needsYou: 0, on: false, paper: paper) {}
                ChiefFootButton(needsYou: 2, on: false, paper: paper) {}
                ChiefFootButton(needsYou: 2, on: true, paper: paper) {}
            }
            .padding(10)
        }
        .frame(width: width)
        .background(paper)
        let fit = NSHostingView(rootView: content).fittingSize
        let size = NSSize(width: fit.width * scale, height: fit.height * scale)
        let host = NSHostingView(rootView: content.scaleEffect(scale, anchor: .topLeading).frame(width: size.width, height: size.height, alignment: .topLeading))
        return snapshot(host, size: size, to: out, label: "qa folders")
    }

    // ─── board ───

    private static func board(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa board: give an output .png path"); return 2 }
        let width = value("--width", in: args).flatMap(Double.init) ?? 1560
        let height = value("--height", in: args).flatMap(Double.init) ?? 1300
        let scale = value("--scale", in: args).flatMap(Double.init) ?? 1
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let theme = AppModel.shared.theme
        print("qa board: style \(theme.user.id), saved mode \(theme.mode.rawValue), isDark \(theme.isDark), scale \(scale)")

        let size = NSSize(width: width, height: height)
        let host = NSHostingView(rootView: QABoard().environment(\.boardScale, scale).frame(width: size.width, height: size.height))
        return snapshot(host, size: size, to: out, label: "qa board")
    }

    /// Draws `host` at `size` in a window that is never ordered in, and writes it as a PNG.
    private static func snapshot(_ host: NSView, size: NSSize, to out: String, label: String) -> Int32 {
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSApp.appearance
        window.contentView = host
        // Let SwiftUI lay out, resolve preferences and settle scroll anchors; nothing is shown.
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { print("\(label): no bitmap"); return 1 }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { print("\(label): no png"); return 1 }
        do { try png.write(to: URL(fileURLWithPath: out)) } catch { print("\(label): \(error.localizedDescription)"); return 1 }
        print("\(label): wrote \(out) (\(rep.pixelsWide)×\(rep.pixelsHigh) px)")
        return 0
    }

    // ─── rows ───

    /// The zach style's tab rows (ZachTabRow) as the sidebar draws them: one per written status, the
    /// active row, a dormant row with its age, a very long title. Real TabModels with no command, so
    /// each starts only a bare login shell, hung up before exit; nothing is saved (`workStatus` comes
    /// in through TabOptions, as a restore does, not through moveWorkStatus, which saves).
    private static func rows(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa rows: give an output .png path"); return 2 }
        let width = value("--width", in: args).flatMap(Double.init) ?? 300
        let scale = value("--scale", in: args).flatMap(Double.init) ?? 1
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let theme = AppModel.shared.theme
        print("qa rows: style \(theme.user.id), saved mode \(theme.mode.rawValue), isDark \(theme.isDark), scale \(scale)")
        guard theme.user.rightTitles else { print("qa rows: these are the zach style's rows; pass -userStyle zach"); return 2 }

        let now = Date()
        func tab(_ id: Int, _ title: String, _ status: WorkStatus, ago: Double = 0) -> TabModel {
            TabModel(id: 990_000 + id, opts: TabOptions(cwd: NSHomeDirectory(), title: title,
                                                        lastActivity: now.addingTimeInterval(-ago * 60), workStatus: status))
        }
        let rows: [(TabModel, active: Bool, dormant: Bool)] = [
            (tab(1, "billing-api", .needs), false, false),
            (tab(2, "notes-app", .review), false, false),
            (tab(3, "mobile-app", .working), false, false),
            (tab(4, "docs-site", .done), false, false),
            (tab(5, "scratch", .idle), false, false),
            (tab(6, "marketing-site", .review), true, false),
            (tab(7, "data-pipeline", .done, ago: 3 * 24 * 60), false, true),
            (TabModel(id: 990_009, opts: TabOptions(cwd: NSHomeDirectory(), title: Watcher.name, lastActivity: now, watches: "qa")), false, false),
            (tab(8, "infrastructure-terraform-modules-shared-load-balancer-health-checks", .needs), false, false),
        ]
        for (t, _, _) in rows where t.opts.cmd != nil { print("qa rows: a fixture runs a command"); return 1 }
        rows[0].0.attention = true; rows[8].0.attention = true   // the dots match the words
        rows[2].0.working = true
        rows[1].0.status = .ready; rows[5].0.status = .ready
        let content = VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                ZachTabRow(tab: r.0, active: r.active, dormant: r.dormant, activate: {}, close: {}, rename: {})
            }
        }
        .padding(.vertical, 8)
        .frame(width: width)
        .background(Color(nsColor: theme.nsColor(theme.current.background)))
        let fit = NSHostingView(rootView: content).fittingSize
        let size = NSSize(width: fit.width * scale, height: fit.height * scale)
        let host = NSHostingView(rootView: content.scaleEffect(scale, anchor: .topLeading)
            .frame(width: size.width, height: size.height, alignment: .topLeading))
        let code = snapshot(host, size: size, to: out, label: "qa rows")
        for (t, _, _) in rows { t.terminate() }
        return code
    }

    // ─── typography ───

    /// This Mac's project list, fixture tab rows, a terminal and the panel. `--custom` tries settings on
    /// (never saved); -textSize N and -userStyle S as arguments set the rest.
    private static func typography(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa type: give an output .png path"); return 2 }
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let theme = AppModel.shared.theme, type = Typography.shared
        type.saves = false
        func tab(_ id: Int, _ dir: String) -> TabModel {
            // the folder has to be there, or the shell stays where Knife was started and the tab is grouped under that
            try? FileManager.default.createDirectory(atPath: "/tmp/knife-qa/" + dir, withIntermediateDirectories: true)
            return TabModel(id: 990_100 + id, opts: TabOptions(cwd: "/tmp/knife-qa/" + dir, title: dir, lastActivity: Date()))
        }
        let tabs = [tab(1, "email-tool"), tab(2, "whop-pos"), tab(3, "rocket-site"), tab(4, "robot")]
        let second = tab(5, "email-tool") // a second tab in the first one's project
        let watcher = TabModel(id: 990_106, opts: TabOptions(cwd: "/tmp/knife-qa/email-tool", title: Watcher.name, // its watcher, opened last
                                                             context: "Knife watcher for email-tool", lastActivity: Date(), watches: "dir:/tmp/knife-qa/email-tool"))
        defer { for t in tabs + [second, watcher] { t.terminate() } }
        second.context = "draft the reply"
        tabs[0].status = .needsInput; tabs[1].working = true; tabs[2].context = "fix the footer"
        var p = Typography.Prefs()
        if args.contains("--custom") {
            p.sidebarFont = "Georgia"; p.sidebarScale = 16.0 / 11; p.sidebarDark = "#FFB454"; p.sidebarLight = "#7A3E00"
            p.termFont = "Menlo"; p.termDark = "#7CFC9A"; p.termLight = "#00521B"
            p.iconTint = "Teal"
            p.iconTints = [Typography.iconKey(tabs[0].opts.cwd): "Red", Typography.iconKey(tabs[1].opts.cwd): "#FF00FF"]
        }
        if args.contains("--contrast") {
            p.sidebarLabels = 1; p.sidebarDetails = 0.8; p.sidebarLines = 0.5; p.sidebarSelection = 0.35
        }
        type.prefs = p
        // volatile, like prefs: never written to the app's own settings
        UserDefaults.standard.setVolatileDomain([FolderIcons.key: args.contains("--emoji") ? "emoji" : "symbols"], forName: UserDefaults.argumentDomain)
        for icon in AppIconChoice.allCases {
            print("qa type: app icon \(icon.name): \(icon.asset.map { NSImage(named: $0).map { "\($0.size)" } ?? "MISSING" } ?? "built in")")
        }
        let term = tabs[3].view
        theme.style(terminal: term)
        print("qa type: terminal \(term.font.fontName) \(term.font.pointSize) pt, text \(term.nativeForegroundColor.hex ?? "?"), dark \(theme.isDark)")
        print("qa type: \(Typography.families.count) fonts, \(Typography.monoFamilies.count) fixed-width")
        let controller = KnifeWindowController(bounds: NSRect(x: 0, y: 0, width: 400, height: 300))
        if args.contains("--projects") { // the fixture tabs in the sidebar itself, two of their projects colored
            RunLoop.current.run(until: Date().addingTimeInterval(0.5)) // the shells reach their folders
            for t in tabs + [second, watcher] { t.refreshRepoGroup() }
            controller.tabs = [tabs[0], second, tabs[1], tabs[2], watcher]
            controller.activeId = tabs[0].id
            type.setTint("Blue", for: tabs[0].repoGroup.key, in: \.projectTints)
            type.setTint("#D9480F", for: tabs[1].repoGroup.key, in: \.projectTints)
            if let p = Projects.list().first { type.setTint("Green", for: Typography.iconKey(p.path), in: \.projectTints) }
        }
        var opened: Int?
        let content = HStack(alignment: .top, spacing: 0) {
            SidebarView(controller: controller).frame(width: 300)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(tabs.enumerated()), id: \.offset) { i, t in
                    TabRow(tab: t, active: i == 2, activate: { opened = i }, close: {}, rename: {})
                        .onDrag { NSItemProvider(object: "qa" as NSString) }
                        .contextMenu { Button("Rename…") {}; IconColorMenu(path: t.opts.cwd, name: t.title) }
                }
                QATerminal(view: term).frame(height: 200).padding(8)
                Spacer(minLength: 0)
            }
            .padding(.top, 38).frame(width: 420)
            .modifier(SidebarInk())
            Divider()
            TypographyPanel().frame(width: 280)
        }
        .frame(height: 640)
        .background(Color(nsColor: theme.nsColor(theme.current.background)))
        let host = NSHostingView(rootView: content)
        term.feed(text: "\u{1b}[2J\u{1b}[Hjoseph@mac ~ % ls\r\nREADME.md  apple  docs\r\n\u{1b}[31mred stays red\u{1b}[0m\r\n")
        let code = snapshot(host, size: NSSize(width: 1002, height: 640), to: out, label: "qa type")
        guard args.contains("--clicks"), code == 0, let window = host.window else { return code }

        // The first row's icon and its title, as the pointer would find them.
        func event(_ kind: NSEvent.EventType, x: CGFloat, y: CGFloat = 50) -> NSEvent {
            NSEvent.mouseEvent(with: kind, location: NSPoint(x: x, y: 640 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func menu(x: CGFloat, y: CGFloat = 50) -> NSMenu? {
            let e = event(.rightMouseDown, x: x, y: y)
            let m = host.hitTest(e.locationInWindow)?.menu(for: e) ?? host.menu(for: e)
            m?.update()
            return m
        }
        if args.contains("--projects") { // the sidebar's first project header, then its first tab: each sets the whole project
            for (what, y, pick) in [("header", 84.0, "Purple"), ("tab", 109.0, "Default")] {
                let m = menu(x: 60, y: y), colors = m?.items.first { $0.title == "Project Color" }?.submenu
                colors?.update()
                print("qa type: right-click on the \(what): \(m?.items.map(\.title) ?? []), colors \(colors?.items.map(\.title) ?? [])")
                if let i = colors?.items.firstIndex(where: { $0.title == pick }) { colors?.performActionForItem(at: i) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                print("qa type: after \(pick): \(type.prefs.projectTints ?? [:])")
            }
            return code
        }
        let onIcon = menu(x: 332), onTitle = menu(x: 380)
        print("qa type: right-click on the icon: \(onIcon?.items.map(\.title) ?? [])")
        print("qa type: right-click on the title: \(onTitle?.items.map(\.title) ?? [])")
        if let i = onIcon?.items.firstIndex(where: { $0.title == "Green" }) {
            onIcon?.performActionForItem(at: i)
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        print("qa type: after Green: \(type.prefs.iconTints?[Typography.iconKey(tabs[0].opts.cwd)] ?? "none")")
        // Clicks only land in a window that's up, so it goes up far off every screen. One click a run: AppKit
        // swallows a second made-up one.
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        NSApp.postEvent(event(.leftMouseUp, x: 332), atStart: false) // a drag source waits for it in the queue
        NSApp.sendEvent(event(.leftMouseDown, x: 332))
        let end = Date().addingTimeInterval(1)
        while Date() < end {
            if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
        }
        print("qa type: a left click on the icon opened row \(opened.map(String.init) ?? "none")")
        return code
    }

    private struct QATerminal: NSViewRepresentable {
        let view: KnifeTermView
        func makeNSView(context: Context) -> KnifeTermView { view }
        func updateNSView(_ v: KnifeTermView, context: Context) {}
    }

    // ─── changelog ───

    private static func changelog(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa changelog: give an output .png path"); return 2 }
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let log = ChangelogWindow.bundled()
        for p in log.people { print("qa changelog: \(p.name) \(p.changes.count)") }
        let size = NSSize(width: 620, height: 680)
        return snapshot(NSHostingView(rootView: ChangelogView(log: log, person: value("--person", in: args))
            .frame(width: size.width, height: size.height)), size: size, to: out, label: "qa changelog")
    }

    // ─── the pinned prompt ───

    private final class OffScreenWindow: NSWindow {
        override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { r } // else AppKit brings it onto a screen
    }

    /// The app's own window and layout with one terminal in it, off every screen. `--replay` feeds what a real
    /// `claude` wrote to a pty of the printed size. Without it, frames shaped like Claude Code's: the prompt on
    /// screen, pushed off, then a click on the strip answered the way Claude Code answers its paging keys.
    private static func sticky(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa sticky: give an output .png path"); return 2 }
        let size = NSSize(width: value("--width", in: args).flatMap(Double.init) ?? 1000,
                          height: value("--height", in: args).flatMap(Double.init) ?? 420)
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let rails = PromptRails.shared
        let tab = TabModel(id: 990_200, opts: TabOptions(cwd: "/tmp", title: "sticky", lastActivity: Date()))
        defer { tab.terminate() }
        let view = tab.view, controller = KnifeWindowController(bounds: NSRect(origin: .zero, size: size))
        var sent: [String] = [], onSend: ((String) -> Void)?
        view.remoteSend = { let s = String(decoding: $0, as: UTF8.self); sent.append(s); onSend?(s) } // nothing reaches the shell
        AppModel.shared.theme.style(terminal: view)
        controller.tabs = [tab]; controller.activeId = tab.id
        let window = OffScreenWindow( // styled like the app's (WindowController)
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.appearance = NSApp.appearance
        guard let host = controller.window?.contentView else { return 1 } // the app's whole ContentView
        controller.window?.contentView = nil
        controller.window = window
        window.contentView = host
        window.setFrame(NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size), display: true)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func settle(_ s: Double = 0.6) {
            let end = Date().addingTimeInterval(s)
            while Date() < end {
                if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.03), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
            }
        }
        func shoot(_ path: String) {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) { // the terminal's own background is its layer's: not in the picture
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
                view.nativeBackgroundColor.setFill(); host.bounds.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            print("qa sticky: wrote \(path)")
        }
        settle(1)
        let t = view.getTerminal()
        print("qa sticky: terminal \(t.cols)×\(t.rows)")
        if let path = value("--replay", in: args) {
            guard let raw = FileManager.default.contents(atPath: path) else { print("qa sticky: can’t read \(path)"); return 1 }
            view.feed(byteArray: [UInt8](raw)[...])
            view.scheduleLinkScan()
            settle()
            rails.take([RailPrompt(id: "p", text: value("--prompt", in: args) ?? "the last prompt")], for: tab)
            settle()
            print("qa sticky: pinned \(view.promptPosition.offTop), fullscreen \(t.isCurrentBufferAlternate)")
            shoot(out)
            return 0
        }

        let prompt = "i want you to 'stick' my last query to the top of knife window when the command line responses push it off screen, and keep it to two lines at most even when what I typed runs on for a good deal longer than that does, like this one"
        let rule = String(repeating: "─", count: t.cols), body = t.rows - 4
        func draw(_ rows: [String]) {
            let all = (rows + Array(repeating: "", count: max(0, body - rows.count))).prefix(body) + [rule, "❯ ", rule, "  ⏵⏵ auto mode on"]
            view.feed(text: "\u{1b}[?1049h\u{1b}[H" + all.map { String($0.prefix(t.cols)) + "\u{1b}[K" }.joined(separator: "\r\n") + "\u{1b}[\(body + 2);3H")
            view.scheduleLinkScan()
        }
        let reply = (1...60).map { "  line \($0) of the reply" }
        var ok = true
        func expect(_ what: String, _ pass: Bool) { print("qa sticky: \(pass ? "ok  " : "FAIL") \(what)"); ok = ok && pass }

        draw(["❯ " + prompt, "", "⏺ On it."]); settle()
        rails.take([RailPrompt(id: "p", text: prompt)], for: tab); settle()
        expect("not pinned while it's on screen", !view.promptPosition.offTop)
        shoot(out.replacingOccurrences(of: ".png", with: "-before.png"))
        draw(Array(reply.suffix(body))); settle()
        expect("pinned once it's pushed off", view.promptPosition.offTop)
        rails.take([RailPrompt(id: "p", text: prompt)], for: tab); settle() // the refresh found no claude here and cleared it
        shoot(out)

        let find = NSMenuItem(); find.tag = NSTextFinder.Action.showFindInterface.rawValue
        view.performTextFinderAction(find); settle(0.3)
        expect("out of the find bar's way", view.findBarVisible && !view.promptPosition.offTop)
        find.tag = NSTextFinder.Action.hideFindInterface.rawValue
        view.performTextFinderAction(find); settle(0.3)
        rails.take([RailPrompt(id: "p", text: prompt)], for: tab); settle()
        expect("and back after", !view.findBarVisible && view.promptPosition.offTop)

        // Claude Code answers PgUp with its own pinned row first, then the prompt itself
        var page = 0
        onSend = { s in
            guard s == "\u{1b}[5~" else { return }
            page += 1
            draw(page < 3 ? ["❯ " + prompt] + reply.prefix(body - 1) : ["", "✻ Brewed", "", "❯ " + prompt, ""] + reply.prefix(body - 5))
        }
        let depth = value("--depth", in: args).flatMap(Double.init) ?? 10 // from the top: 10 is under the titlebar, 40 is clear of it
        print("qa sticky: strip \(view.promptPosition.stripHeight) pt, clicking \(depth) pt down")
        func event(_ kind: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: kind, location: NSPoint(x: host.bounds.width / 2, y: host.bounds.height - depth), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: false) // queued first, as in `type --clicks`
        NSApp.sendEvent(event(.leftMouseDown))
        settle(1.6)
        expect("a click pages up to it", sent.first == "\u{1b}[1;5F" && page == 3)
        expect("and lights its own row", view.selection.active && view.selection.start.row == 3)
        expect("then it isn't pinned", !view.promptPosition.offTop)
        return ok ? 0 : 1
    }

    // ─── Linear issues ───

    /// A terminal off every screen with issue names in it, and real mouse-moved events over them.
    private static func linear(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa linear: give an output .png path"); return 2 }
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let size = NSSize(width: 820, height: 420)
        let tab = TabModel(id: 990_300, opts: TabOptions(cwd: "/tmp", title: "linear", lastActivity: Date()))
        defer { tab.terminate(); KnifeTermView.pointerStandIn = nil }
        let view = tab.view
        view.remoteSend = { _ in } // nothing reaches the shell
        AppModel.shared.theme.style(terminal: view)
        let window = OffScreenWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSApp.appearance
        let host = NSView(frame: NSRect(origin: .zero, size: size)) // as in TerminalPane
        host.wantsLayer = true
        view.frame = host.bounds
        host.addSubview(view)
        window.contentView = host
        window.setFrame(NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size), display: true)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func settle(_ s: Double) {
            let end = Date().addingTimeInterval(s)
            while Date() < end {
                if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
            }
        }
        func shoot(_ name: String) {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) { // the terminal's own background is its layer's: not in the picture
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
                view.nativeBackgroundColor.setFill(); view.bounds.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            let path = out.replacingOccurrences(of: ".png", with: name + ".png")
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            print("qa linear: wrote \(path)")
        }
        var ok = true
        func expect(_ what: String, _ pass: Bool) { print("qa linear: \(pass ? "ok  " : "FAIL") \(what)"); ok = ok && pass }
        func move(_ col: Int, _ row: Int) {
            let (w, h) = view.cellSize()
            let p = NSPoint(x: (CGFloat(col) + 0.5) * w, y: view.bounds.height - (CGFloat(row) + 0.5) * h)
            KnifeTermView.pointerStandIn = p
            NSApp.sendEvent(NSEvent.mouseEvent(with: .mouseMoved, location: view.convert(p, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!)
        }
        settle(0.5)
        let rows = view.getTerminal().rows
        func draw(_ top: String = "") {
            view.feed(text: "\u{1b}[?1049h\u{1b}[2J\u{1b}[H" + top + "⏺ Fixed ENG-20, and ENG-21 is next. Saved as UTF-8.\r\n  https://linear.app/acme/issue/ENG-22/a-title\r\n  ENG-404\u{1b}[\(rows);1H  last row: ENG-20\u{1b}[6;1H")
            view.scheduleLinkScan(); settle(0.3)
        }
        draw()
        expect("nothing is a link to an issue without a workspace", !view.linkSummary().contains("ENG-20"))
        move(10, 0); settle(0.5)
        expect("and no card", view.issueCard == nil)
        let long = LinearIssue(id: "ENG-20", title: "Guests who open a shared page on their phone are asked to sign in twice", state: "In Progress", stateColor: "#f2c94c", assignee: "sam",
                               project: "Guest access", priority: "High", summary: "The link signs them in, then the page checks for a team account before it looks at the share. Seen on iPhone only, since the cookie is set for the wrong path there.")
        LinearIssues.shared.take(LinearWorkspace(name: "Acme", urlKey: "acme", teams: ["ENG"]), answers: [
            "ENG-20": .issue(long), "ENG-22": .issue(LinearIssue(id: "ENG-22", title: "Short one", state: "Todo")),
            "ENG-404": .problem("Your key can’t see an issue with this name")])
        draw()
        let links = view.linkSummary()
        expect("issue names are links, UTF-8 isn’t", links.contains("https://linear.app/acme/issue/ENG-20") && links.contains("/ENG-21") && !links.contains("UTF-8"))
        move(10, 0); settle(0.15)
        expect("no card while the pointer is passing", view.issueCard == nil)
        settle(0.5)
        expect("a card once it rests", view.issueCard != nil)
        shoot("")
        move(70, 0); settle(0.05)
        expect("gone when it moves off", view.issueCard == nil)
        move(10, 1); settle(0.5)
        expect("a linear.app address has one too", view.issueCard != nil); shoot("-address")
        move(3, 2); settle(0.5); shoot("-problem")
        move(21, 0); settle(0.5); shoot("-loading")
        move(14, rows - 1); settle(0.5)
        expect("on the last row it’s above the name, inside the terminal", view.issueCard.map { view.bounds.contains($0.frame) && $0.frame.minY > view.cellSize().h } == true)
        shoot("-last-row")
        move(10, 0); settle(0.5)
        draw("\r\n\r\n\r\n"); settle(0.3)
        expect("gone when the rows move under it", view.issueCard == nil)
        draw(); move(11, 0); settle(0.5)
        let back = view.issueCard != nil
        window.contentView = NSView(); settle(0.1)
        expect("gone with its tab", back && view.issueCard == nil)
        let settings = NSHostingView(rootView: SettingsView().frame(width: SettingsWindow.width))
        return max(snapshot(settings, size: settings.fittingSize, to: out.replacingOccurrences(of: ".png", with: "-settings.png"), label: "qa linear"), ok ? 0 : 1)
    }

    // ─── tab folders and statuses ───

    /// The sidebar with folders and every status. `--folded`: groups shut, `--quiet`: the quiet lines open,
    /// `--menus`: what right-clicks offer.
    /// `--sheet`: Organize Tabs with a made-up proposal instead (`--live`: Claude's). `--check`: hook sequences and folder actions
    /// run on the real tabs and window, pass or fail printed. Opening tabs saves the session, so only in a
    /// throwaway home: CFFIXED_USER_HOME=<dir>.
    private static func tabFolders(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--"), ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil
        else { print("qa tab-folders: give an output .png path, with CFFIXED_USER_HOME set"); return 2 }
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        TabFolders.saves = false; Typography.shared.saves = false
        TabFolders.list = TabFolderList()
        let wc = KnifeWindowController(bounds: NSRect(x: 0, y: 0, width: 400, height: 300)), app = AppModel.shared
        defer { for t in wc.tabs { t.terminate() } }
        func tab(_ dir: String, _ context: String, in folder: String? = nil, days: Double = 0) -> TabModel {
            let path = "/tmp/knife-qa/" + dir
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return wc.addTab(TabOptions(cwd: path, title: dir, context: context, lastActivity: Date().addingTimeInterval(-days * 86_400),
                                        folder: folder.flatMap { TabFolders.list.named($0)?.id }), activateIt: false)
        }
        func wait(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }
        let types = tab("platform", "supplier types sidebar", in: "Supplier pages"), vendors = tab("platform", "vendors tab layout", in: "Supplier pages")
        let sorting = tab("design-system", "contact name sorting", in: "Supplier pages")
        let old = tab("platform", "supplier property editing", in: "Supplier pages", days: 3)
        _ = tab("platform", "supplier row wrapping", in: "Supplier pages", days: 4)
        let contract = tab("whop-pos", "contract draft", in: "Client proposals")
        _ = tab("platform", "proposal share card", in: "Client proposals")
        let mine = tab("knife-terminal", "tab folders"), prompt = tab("email-tool", "follow-up to supplier"), site = tab("platform", "login error")
        let dormant = tab("email-tool", "inbox cleanup", days: 2)
        _ = tab("platform", "talent page load", days: 5)
        wait(0.5)
        for t in wc.tabs { t.refreshRepoGroup() }
        wc.activeId = mine.id

        let symbols = [FolderIcons.key: "symbols"] // volatile: never written to the app's own settings
        UserDefaults.standard.setVolatileDomain(symbols, forName: UserDefaults.argumentDomain)

        var failed = 0
        func check(_ what: String, _ ok: Bool) { if !ok { failed += 1 }; print("qa tab-folders: \(ok ? "ok    " : "FAILED") \(what)") }
        if args.contains("--check") {
            let t = types
            app.attention(id: t.id, type: "UserPromptSubmit"); check("a prompt: working", t.urgency == .working)
            app.attention(id: t.id, type: "Stop", hook: ["last_assistant_message": "Built it.\n\nWant me to merge it?"]); wait(2.3)
            check("ends on a question: needs you", t.urgency == .needsYou && t.asks && !t.working)
            app.attention(id: t.id, type: "idle_prompt"); check("the idle nag changes nothing", t.status == .ready && t.asks)
            t.seen(); t.status = .idle
            check("looking at it isn't answering it", t.urgency == .needsYou)
            app.attention(id: t.id, type: "UserPromptSubmit"); check("answering it is", t.urgency == .working && !t.asks)
            app.attention(id: t.id, type: "Stop", hook: ["last_assistant_message": "Merged."]); wait(2.3)
            check("ends on a statement: done", t.urgency == .finished)
            t.seen(); t.status = .idle; check("done goes once looked at", t.urgency == .none)
            app.attention(id: t.id, type: "idle_prompt"); check("and the nag doesn't bring it back", t.urgency == .none)
            t.foundAsk(); check("a second look can find an ask", t.urgency == .needsYou)
            t.markDone(); check("mark as done", t.urgency == .none)
            t.foundAsk(); check("which sticks for that turn", t.urgency == .none)
            app.attention(id: t.id, type: "permission_prompt"); check("a permission prompt: needs you", t.urgency == .needsYou)
            app.attention(id: t.id, type: "PostToolUse"); check("allowed: working", t.urgency == .working)
            app.attention(id: t.id, type: "permission_prompt"); t.view.onInterrupt?(); check("Esc on a prompt: no longer needs you", t.status != .needsInput)
            t.seen(); t.status = .idle; t.working = false

            app.windows = [wc]; types.asks = true; app.saveSession("qa"); app.windows = []; types.asks = false
            let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(Instance.supportFolder + "/session.json")
            let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(AppModel.SavedSession.self, from: $0) }?.windows.first?.tabs ?? []
            check("saved with their folders and asks", saved.count == wc.tabs.count && saved.filter { $0.folder != nil }.count == 7
                  && saved.filter { $0.asks == true }.map(\.context) == [types.context])

            func folder(_ t: TabModel) -> String? { TabFolders.list[t.opts.folder]?.name }
            wait(0.1); wc.freezeTabGroups(true)
            wc.file([mine.id], intoFolderNamed: "New one")
            check("filed while the pointer is over the list", wc.tabSections.contains { $0.group.name == "New one" && $0.ids == [mine.id] })
            check("and marked as placed by hand", mine.opts.placed && folder(mine) == "New one")
            wc.file([mine.id], into: nil); check("taken out: the folder goes", folder(mine) == nil && !TabFolders.list.folders.contains { $0.name == "New one" })
            wc.freezeTabGroups(false)
            let before = wc.tabs.map { $0.opts.folder }, folders = TabFolders.list
            wc.organize([("Email", [prompt.id, dormant.id, mine.id]), ("Supplier pages", [types.id])], byHand: [prompt.id])
            check("organize files what it was given", folder(prompt) == "Email" && folder(dormant) == "Email" && folder(types) == "Supplier pages")
            check("not a tab placed by hand", folder(mine) == nil)
            check("one moved in the sheet counts as by hand", prompt.opts.placed && !dormant.opts.placed)
            check("a folder left empty goes", !TabFolders.list.folders.contains { $0.name == "Client proposals" })
            wc.undoOrganize(); check("undo puts it all back", wc.tabs.map { $0.opts.folder } == before && TabFolders.list == folders && !prompt.opts.placed)
            wc.renameFolder(contract.opts.folder!, to: "Proposals"); check("renamed", folder(contract) == "Proposals")
            wc.moveFolder(contract.opts.folder!, by: -1); check("moved up", wc.tabSections.first?.group.name == "Proposals")
            let gone = contract.opts.folder!; wc.activeId = contract.id; wc.closeFolder(gone)
            check("closed with its tabs", wc.tabs.count == 10 && TabFolders.list[gone] == nil && wc.activeId != nil && wc.tabs.contains { $0.id == wc.activeId })
            wc.ungroupFolder(types.opts.folder!); check("ungrouped", TabFolders.list.folders.isEmpty && wc.tabs.count == 10)
            print("qa tab-folders: \(failed == 0 ? "all passed" : "\(failed) FAILED")")
            return failed == 0 ? 0 : 1
        }

        types.asks = true; vendors.working = true; sorting.attention = true; old.asks = true; contract.attention = true
        mine.working = true; prompt.status = .needsInput; site.attention = true; dormant.asks = true
        wait(0.2)
        if args.contains("--sheet") {
            let rows = OrganizeTabs.rows(wc).map { r in var r = r; if r.id == mine.id { r.placed = true }; return r }
            let existing = TabFolders.list.folders.map(\.name)
            let live = args.contains("--live") ? OrganizeTabs.propose(rows, existing: existing, dir: Manifest.dir + "/recap") : []
            if args.contains("--live") { print("qa tab-folders: Claude proposes \(live.map { $0.map { "\($0.name) \($0.ids.count)" }.description } ?? "nothing usable")") }
            var plan: OrganizePlan? = OrganizePlan(rows: rows, existing: existing,
                                                   proposal: args.contains("--live") ? live ?? [] : [.init(name: "Email and errands", ids: [prompt.id, dormant.id]), .init(name: "Supplier pages", ids: [site.id])])
            let view = OrganizeTabsView(plan: Binding(get: { plan }, set: { plan = $0 }), failed: false, retry: {}, apply: {}, close: {})
                .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: view)
            return snapshot(host, size: host.fittingSize, to: out, label: "qa tab-folders")
        }
        var folds = args.contains("--folded") ? wc.tabSections.map(\.id) : []
        if args.contains("--quiet") { folds += wc.tabSections.map(\.quietKey) }
        UserDefaults.standard.setVolatileDomain(symbols.merging([TabGroups.foldsKey: folds.joined(separator: "\n")]) { $1 }, forName: UserDefaults.argumentDomain)
        let host = NSHostingView(rootView: SidebarView(controller: wc).frame(width: 300, height: 760)
            .background(Color(nsColor: app.theme.nsColor(app.theme.current.background))))
        let code = snapshot(host, size: NSSize(width: 300, height: 760), to: out, label: "qa tab-folders")
        guard args.contains("--menus"), code == 0, let window = host.window else { return code }
        func menu(y: CGFloat) -> NSMenu? { // as a right-click there would find it
            let e = NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 90, y: 760 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            let m = host.hitTest(e.locationInWindow)?.menu(for: e) ?? host.menu(for: e)
            m?.update()
            return m
        }
        func pick(_ m: NSMenu?, _ title: String) {
            if let i = m?.items.firstIndex(where: { $0.title == title }) { m?.performActionForItem(at: i) } else { print("qa tab-folders: no \(title)") }
            wait(0.3)
        }
        for (what, y) in [("the folders header", 57.0), ("a folder", 84.0), ("its first tab", 109.0), ("a project", 317.0)] {
            print("qa tab-folders: right-click on \(what): \(menu(y: y)?.items.map { $0.title.isEmpty ? "-" : $0.title } ?? [])")
        }
        let move = menu(y: 109)?.items.first { $0.title == "Move to Folder" }?.submenu
        move?.update(); print("qa tab-folders: move to: \(move?.items.map(\.title) ?? [])")
        pick(move, "Client proposals"); print("qa tab-folders: now in \(TabFolders.list[types.opts.folder]?.name ?? "none")")
        pick(menu(y: 84), "Move Folder Down"); print("qa tab-folders: folders \(wc.tabTiers.first?.repos.map(\.group.name) ?? [])")
        return code
    }

    // ─── new project ───

    /// The Settings page, with what new tabs start and the command every model in a "+"'s right-click types.
    /// `--menu`: that menu's items instead, laid out as a list. A pick is saved, so only into a throwaway home:
    /// CFFIXED_USER_HOME=<dir>. That doesn't move UserDefaults: give the start choice as `-newTabStart claude`.
    private static func newTabs(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa new-tabs: give an output .png path"); return 2 }
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let catalog = TeamModelCatalog.shared
        if let i = args.firstIndex(of: "--pick") {
            guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil, i + 3 < args.count, let a = Agent(rawValue: args[i + 1]),
                  let f = catalog.families(for: a).first(where: { $0.id == args[i + 2] })
            else { print("qa new-tabs: --pick <agent> <model> <effort>, with CFFIXED_USER_HOME set"); return 2 }
            catalog.setModel(f, for: a, dir: NewTabs.modelsDir)
            catalog.setEffort(args[i + 3], for: a, dir: NewTabs.modelsDir)
        }
        print("qa new-tabs: start \(NewTabs.start.rawValue), agent \(NewTabs.agent?.rawValue ?? "none"), a project's + asks \(NewTabs.projectAsks)")
        for a in NewTabs.agents {
            let cmd = a.launchCommand()
            print("qa new-tabs: \(a.rawValue): \(cmd) | detected \(Agent.detect(cmd).map(\.rawValue)) | \(NewTabs.label(a))")
            for f in catalog.families(for: a) { print("qa new-tabs:     \(f.label): \(a.launchCommand(model: f))") }
        }
        let host = args.contains("--menu")
            ? NSHostingView(rootView: AnyView(VStack(alignment: .leading, spacing: 4) { NewTabMenu(nyc: {}) { _, _, _ in } }.padding(12).frame(width: 260)))
            : NSHostingView(rootView: AnyView(SettingsView().frame(width: SettingsWindow.width)))
        return snapshot(host, size: host.fittingSize, to: out, label: "qa new-tabs")
    }

    /// The sidebar's button and both sheets. `--live` reads the team's repos with the real `gh` call
    /// (run it under a Finder app's environment) and prints what a click on the first would type; nothing is cloned.
    private static func newProject(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa new-project: give an output .png path"); return 2 }
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let query = value("--query", in: args) ?? ""
        var repos = [TeamRepo(fullName: "acme/crm", description: "Customers, orders and test rides"),
                     TeamRepo(fullName: "acme/web", description: "The public site, with a description long enough that it has to be cut off at the end of the row"),
                     TeamRepo(fullName: "sam/notes")]
        var here: Set<String> = ["acme/web"], problem: String? = args.contains("--problem") ? "couldn’t read acme" : nil
        if args.contains("--live") {
            final class Box: @unchecked Sendable { var got: TeamRepoStore.Loaded? }
            let box = Box(), start = Date()
            Task.detached { let got = await TeamRepoStore.load(); await MainActor.run { box.got = got } }
            while box.got == nil, Date().timeIntervalSince(start) < 60 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            guard let got = box.got else { print("qa new-project: no answer in 60 s"); return 1 }
            let took = Date().timeIntervalSince(start), checkouts = NewProject.checkouts()
            repos = got.repos; problem = got.problem; here = Set(checkouts.keys)
            print(String(format: "qa new-project: %d repos in %.1f s, problem: %@", repos.count, took, problem ?? "none"))
            print("qa new-project: owners \(Set(repos.map(\.owner)).sorted())")
            for r in repos where here.contains(r.id) { print("qa new-project: here \(r.fullName) → \(checkouts[r.id] ?? "")") }
            if let r = TeamRepo.matching(query, in: repos).first {
                print("qa new-project: first \(r.fullName): " + (checkouts[r.id].map { "opens \($0)" }
                    ?? NewProject.destination(for: r, in: NewProject.root).map { NewProject.cloneCommand(r, to: $0, then: ClaudeAccounts.shared.launchCommand()) } ?? "no free folder"))
            }
        }
        let content = VStack(alignment: .leading, spacing: 16) {
            NewProjectButton()
            CreateProjectView(create: { _ in nil }, close: {}, typed: "My new thing").border(Color.primary.opacity(0.2))
            PullProjectView(repos: repos, loading: false, problem: problem, here: here, retry: {}, pull: { _ in nil }, close: {}, query: query)
                .border(Color.primary.opacity(0.2))
        }
        .padding(16)
        .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: content)
        return snapshot(host, size: host.fittingSize, to: out, label: "qa new-project")
    }

    // ─── usage ───

    /// The usage panel: fixtures for each state a column can be in, or with --live the real accounts.
    private static func usage(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa usage: give an output .png path"); return 2 }
        let width = value("--width", in: args).flatMap(Double.init) ?? 1500
        let scale = value("--scale", in: args).flatMap(Double.init) ?? 1
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let theme = AppModel.shared.theme, now = Date()
        var columns: [AccountColumn], today: [String: TokenLedger.ByModel], chatTokens: TokenLedger.ByModel?
        if args.contains("--live") {
            let store = UsageStore.shared, accounts = ClaudeAccounts.shared
            store.refresh(force: true)
            let counted = Date()
            store.count(chat: value("--chat", in: args))
            while store.today.isEmpty, Date().timeIntervalSince(counted) < 30 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
            print(String(format: "qa usage: counted today's transcripts in %.2f s", Date().timeIntervalSince(counted)))
            let again = Date(); store.count(chat: value("--chat", in: args))
            while store.counting, Date().timeIntervalSince(again) < 30 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            print(String(format: "qa usage: counted again in %.2f s", Date().timeIntervalSince(again)))
            today = store.today; chatTokens = store.chatTokens?.models
            for (a, models) in today { for (m, u) in models { print("qa usage: today \(a) \(m) \(u)") } }
            for (m, u) in chatTokens ?? [:] { print("qa usage: chat \(m) \(u)") }
            let end = now.addingTimeInterval(60)
            repeat { RunLoop.current.run(until: Date().addingTimeInterval(0.5)) }
            while Date() < end && (accounts.refreshing || store.columns(accounts).contains { $0.state == .loading })
            columns = store.columns(accounts)
            for c in columns { print("qa usage: \(c.id) [\(c.plan)] \(c.state) " + c.windows.map { "\($0.label)=\(Int($0.used.rounded()))%" }.joined(separator: " ")) }
        } else {
            func w(_ l: String, _ p: Double, _ h: Double?) -> LimitWindow { LimitWindow(l, used: p, resets: h.map { now.addingTimeInterval($0 * 3600) }) }
            columns = [
                AccountColumn(id: "main", title: "Claude 1", plan: "max 5x", windows: [w("5h", 35, 2), w("week", 72, 90), w("Fable week", 96, 90)], state: .ready, today: 1_204_000_000, todayDollars: 1412.5),
                AccountColumn(id: "worker", title: "Claude 2", plan: "max 5x"),
                AccountColumn(id: "codex", title: "Codex", state: .failed("Couldn’t read the limits")),
                AccountColumn(id: "agy", title: "Antigravity", windows: [w("Gemini 5h", 25, 1), w("Gemini week", 100, 60), w("Claude/GPT 5h", 0, nil), w("Claude/GPT week", 9, 25)], state: .ready),
                AccountColumn(id: "cursor", title: "Cursor", state: .website("Only on cursor.com", URL(string: "https://cursor.com")!)),
            ]
            func t(_ n: Int, _ d: Double, priced: Bool = true) -> TokenUse { TokenUse(input: n / 100, output: n / 50, cacheRead: n - n / 100 - n / 50, dollars: d, priced: priced) }
            today = ["main": ["Opus 5.6": t(1_100_000_000, 1210), "Fable 5.2": t(104_000_000, 202.5), "Haiku 5.5": t(9_400_000, 0.41), "Sonnet 5.6": t(310_000, 0.09)]]
            chatTokens = args.contains("--no-chat") ? nil : ["Opus 5.6": t(8_581_000, 5.31), "Haiku 5.5": t(41_000, 0.01)]
        }
        let payload = #"{"session_id":"s","effort":{"level":"high"},"model":{"display_name":"Opus 5.6"},"cost":{"total_cost_usd":1284.5,"total_duration_ms":45296000,"total_api_duration_ms":11592000,"total_lines_added":6429,"total_lines_removed":1511},"context_window":{"total_input_tokens":235773,"context_window_size":1000000}}"#
        let face = UsageFace(chat: args.contains("--no-chat") ? nil : ChatUsage(statusLine: Data(payload.utf8)), chatTokens: chatTokens, today: today, columns: columns, current: "main", now: now) {}
            .environment(\.boardScale, scale).frame(width: width)
            .background(Color(nsColor: theme.nsColor(theme.current.background)))
        let host = NSHostingView(rootView: face)
        return snapshot(host, size: NSSize(width: width, height: host.fittingSize.height), to: out, label: "qa usage")
    }

    // ─── recap ───

    /// The recap RecapStore would write for this transcript at the end of a turn, through the same
    /// call (RecapStore.write → Manifest.run), off the main thread as there.
    private static func recap(_ args: [String]) -> Int32 {
        guard let path = args.first else { print("qa recap: give a transcript .jsonl path"); return 2 }
        guard let read = TranscriptReader.transcript(.init(cwd: nil, transcript: path, claimed: [])), !read.msgs.isEmpty else {
            print("qa recap: FAILED, no messages read from \(path)"); return 1
        }
        guard let prompt = RecapWriter.prompt(messages: Array(read.msgs.suffix(40)), status: RecapStore.status(.idle)) else {
            print("qa recap: FAILED, nothing to summarise"); return 1
        }
        let cwd = Manifest.dir + "/recap"
        let start = Date()
        final class Box: @unchecked Sendable { var out: (recap: String, waiting: String, next: String)? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async { box.out = RecapStore.write(prompt, cwd: cwd); done.signal() }
        done.wait()
        let secs = String(format: "%.1f", Date().timeIntervalSince(start))
        let local = Manifest.userPATH.split(separator: ":").contains { $0 == NSHomeDirectory() + "/.local/bin" }
        print("qa recap: \(read.msgs.count) messages, \(read.codex ? "codex" : "claude"); PATH has ~/.local/bin: \(local)")
        guard let out = box.out else {
            print("qa recap: FAILED after \(secs) s (claude -p gave no output or no usable JSON)"); return 1
        }
        print("recap:   \(out.recap)\nwaiting: \(out.waiting.isEmpty ? "(none)" : out.waiting)\nnext:    \(out.next.isEmpty ? "(none)" : out.next)")
        print("qa recap: ok in \(secs) s")
        return 0
    }

    // ─── team (MultiAgentPane) ───

    private static func team(_ args: [String]) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa team: give an output .png path"); return 2 }
        let width = value("--width", in: args).flatMap(Double.init) ?? 1100
        let height = value("--height", in: args).flatMap(Double.init) ?? 920
        let isThree = args.contains("--three")
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }

        let wc = KnifeWindowController(window: nil)
        let tab = TabModel(id: 990_099, opts: TabOptions(cwd: NSHomeDirectory(), title: "industrial-design-app"))
        tab.agents = isThree ? [.agy, .codex, .claude] : [.claude, .codex]
        tab.mode = .debate
        defer { tab.terminate() }

        let now = Date().timeIntervalSince1970
        let claudeProposal = """
        ### Keep `industrial-design-app` as the single base

        Most of the consolidation has already happened — folding the remaining geometry engines into `industrial-design-app` avoids throwing away 378 passing tests.

        - **`src/server/factory.ts`** — mount the deterministic `build123d` quote and lineage APIs directly behind existing auth.
        - **`src/web/StudioView.tsx`** — unify moodboard, CAD Gang, and verified-geometry checkout in one workspace.

        ### Key risk

        - Never allow unverified AI renders or imported meshes into verified-checkout quotes (`lineage.ts` check required).
        """
        let codexProposal = """
        ### Exact changes

        All destinations below live in `anything-factory`.

        - **`apps/web/src/{main,Home,Design,Saved}.tsx`** — unify navigation and project management. Port Industrial Design's `src/web/{moodboard,research,real,studio-viewer,electronics,make,revise}.tsx` as native components.
        - **`packages/shared/src/{workspace,design,brief}.ts`** — introduce distinct concept and manufactured-model revisions with shared ancestry, dimensions and ownership.
        - **`workers/studio/src/index.ts`** (new) — encapsulate Industrial Design's AI, CAD Gang and electronics orchestration.

        ### Critical risks

        - **Manufacturing integrity.** Factory's `lineage.ts` and `offers.ts` require verified geometry.
        - **Migration.** Industrial Design's local branch is **20 commits ahead of origin** with uncommitted changes.
        """
        let mergedPlan = """
        1. Commit the 20 local commits on `industrial-design-app` first so no work is lost.
        2. Keep `industrial-design-app` as the studio shell and port Factory's verified `lineage.ts` / `offers.ts` checkout gate as a strict module.
        3. Validate with the parametric phone stand and Aroma Pod Warmer before archiving `anything-factory`.
        """
        func line(_ dict: [String: Any]) -> String {
            let d = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
            return String(decoding: d, as: UTF8.self)
        }
        let teamList = isThree ? ["agy", "codex", "claude"] : ["claude", "codex"]
        let models: [String: String] = [
            "claude": "opus-5-5 · high",
            "codex": "gpt-6.3-astra · persistent",
            "agy": "Gemini 4 Neon (XHigh)",
        ]
        var evs: [[String: Any]] = [
            ["type": "session", "ts": now - 200, "agents": teamList, "mode": "debate", "lead": teamList[0], "dir": "/tmp/qa-team", "models": models],
            ["type": "user", "ts": now - 190, "turn": 1, "text": "Look at industrial-design-app and anything-factory and figure out the best way to combine them into one."],
            ["type": "route", "ts": now - 189, "turn": 1, "how": "debate", "why": "architecture decision", "team": teamList],
            ["type": "phase", "ts": now - 188, "turn": 1, "phase_id": "1-r1", "kind": "round", "label": "Round 1/4 · Independent proposals", "agents": teamList, "round": 1, "total": 4],
            ["type": "agent_tool", "ts": now - 160, "turn": 1, "phase_id": "1-r1", "agent": "claude", "tool": "Read", "detail": "README.md"],
            ["type": "agent_tool", "ts": now - 140, "turn": 1, "phase_id": "1-r1", "agent": "claude", "tool": "Bash", "detail": "git log -n 5 --oneline"],
            ["type": "agent_tool", "ts": now - 120, "turn": 1, "phase_id": "1-r1", "agent": "codex", "tool": "run", "detail": "rg --files src tests"],
            ["type": "agent_done", "ts": now - 114, "turn": 1, "phase_id": "1-r1", "agent": "claude", "model": "opus-5-5 · high", "status": "ok", "elapsed": 74, "verdict": "AGREE", "text": claudeProposal],
            ["type": "agent_done", "ts": now - 18, "turn": 1, "phase_id": "1-r1", "agent": "codex", "model": "gpt-6.3-astra · persistent", "status": "ok", "elapsed": 170, "verdict": "DISAGREE", "text": codexProposal],
        ]
        if isThree {
            evs.append(["type": "agent_tool", "ts": now - 20, "turn": 1, "phase_id": "1-r1", "agent": "agy", "tool": "Read", "detail": "packages/shared/src/design.ts"])
        } else {
            evs.append(["type": "consensus", "ts": now - 10, "turn": 1, "title": "Merged Plan", "badge": "best of both", "text": mergedPlan, "artifact": "/tmp/qa-team/1/final.txt"])
            evs.append(["type": "awaiting_action", "ts": now - 9, "turn": 1, "lead": "claude", "agents": ["claude", "codex"], "can_review": true])
        }
        let session = MultiAgentLogReader.parse(Data((evs.map(line).joined(separator: "\n") + "\n").utf8))

        let size = NSSize(width: width, height: height)
        let view = MultiAgentPane(controller: wc, tab: tab, previewSession: session)
            .frame(width: size.width, height: size.height)
        return snapshot(NSHostingView(rootView: view), size: size, to: out, label: "qa team")
    }
}

/// The board as BoardView draws it, from fixtures: the same BoardContent and SessionCardFace.
private struct QABoard: View {
    @ObservedObject private var theme = AppModel.shared.theme
    @FocusState private var focus: Int?
    private let items = QAFixtures.items()

    var body: some View {
        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let live = BoardLayout.arrange(items.map { .init(id: $0.id, section: $0.section, unread: $0.unread) })
        // held since before the unread card was opened: it'd now sort after its neighbour, so re-sort shows
        var held = live
        if var f = held[.finished], f.count > 1 { f.swapAt(0, 1); held[.finished] = f }
        let shown = BoardLayout.frozen(held, live: live)
        return ScrollView {
            BoardContent(shown: shown, counts: live.mapValues(\.count), agyHidden: 2,
                         moved: BoardLayout.moved(shown: shown, live: live), resort: {}) { id in
                if let item = byId[id] {
                    SessionCardFace(item: item, exchange: item.exchange(expanded: QAFixtures.expanded.contains(id) ? true : nil,
                                                                  shownIn: shown.first { $0.value.contains(id) }?.key ?? item.section),
                                    draft: .constant(QAFixtures.drafts[id] ?? ""), focus: $focus,
                                    open: {}, send: {}, toggle: {}, rewrite: {})
                }
            }
        }
        .background(Color(nsColor: theme.nsColor(theme.current.background)))
    }
}

/// Made-up sessions covering every state a card can be in. Generic text only.
private enum QAFixtures {
    static let expanded: Set<Int> = [12]
    static let drafts: [Int: String] = [1: "yes, the second wording"]

    static func items() -> [BoardItem] {
        let now = Date()
        func ago(_ m: Double) -> Date { now.addingTimeInterval(-m * 60) }
        func m(_ id: String, _ k: ChatMessage.Kind, _ t: String, _ d: String? = nil) -> ChatMessage {
            ChatMessage(id: id, kind: k, text: t, detail: d)
        }
        let longAgent = """
            I've finished the export rework. Two wordings for the share menu are possible:

            1. **Share as file**: matches the system menus, but hides that it's a PDF.
            2. **Export PDF…**: says what you get, and the ellipsis says a dialog follows.

            Everything else is in: the progress bar, the cancel button and the error when the disk is full. \
            The unit tests pass (48 of 48) and the UI tests pass on both simulators. Which wording should I ship?
            """
        return [
            // waiting: a recap with an ask, and a long last message to answer from
            BoardItem(id: 1, emoji: "🌲", title: "notes-app", context: "Export to PDF", agent: "claude",
                      section: .waiting, attention: true,
                      recap: "PDF export is done and all 48 tests pass; only the share-menu wording is left to pick.",
                      ask: "Pick the share-menu wording: \"Share as file\" or \"Export PDF…\"",
                      next: "", recapState: .current, recapAt: ago(10), updated: ago(12), lastAgent: longAgent,
                      excerpt: [m("1a", .user, "rework the pdf export"), m("1b", .assistant, longAgent)]),
            // waiting: a permission prompt, no recap yet
            BoardItem(id: 2, emoji: "🦊", title: "billing-api", context: "Retry failed webhooks", agent: "claude",
                      section: .waiting, attention: true,
                      ask: "answer the prompt in its tab", recapState: .writing, updated: ago(0.3),
                      lastAgent: "The retry job needs the staging database. I'll run the migration there first.",
                      pendingTool: m("2c", .tool, "Bash · Run the migration against staging",
                                     "npm run migrate -- --env staging --step 42"),
                      lastTool: "Bash · Run the migration against staging",
                      excerpt: [m("2a", .user, "retry the failed webhooks"),
                                m("2b", .assistant, "The retry job needs the staging database. I'll run the migration there first."),
                                m("2c", .tool, "Bash · Run the migration against staging")]),
            // waiting: a very long title and context
            BoardItem(id: 3, emoji: "🐙", title: "infrastructure-terraform-modules-shared",
                      context: "Move the load balancer health checks to the new monitoring account and retire the old alarms",
                      agent: "codex", section: .waiting, attention: true,
                      recap: "New health checks are live in the monitoring account; the old alarms still fire alongside them.",
                      ask: "Approve deleting the 14 old alarms", next: "", recapState: .current,
                      recapAt: ago(3), updated: ago(4), lastAgent: "Shall I delete the 14 old alarms now?",
                      excerpt: [m("3a", .assistant, "Shall I delete the 14 old alarms now?")]),
            // working: a current recap
            BoardItem(id: 4, emoji: "🐝", title: "mobile-app", context: "Dark mode for settings", agent: "claude",
                      section: .working, working: true,
                      recap: "Settings screens are converted to semantic colours; the account screen is in progress.",
                      recapState: .current, recapAt: ago(1), updated: ago(0.2),
                      lastAgent: "Converting the account screen next.",
                      lastTool: "Edit · Sources/Settings/AccountView.swift",
                      excerpt: [m("4a", .user, "dark mode for settings please")]),
            // working: a stale recap, background work
            BoardItem(id: 5, emoji: "🦉", title: "docs-site", context: "Search index", agent: "claude",
                      section: .working, working: true,
                      background: "2 in background", backgroundHelp: "Still running in the background:\n1 sub-agent\nnpm run dev",
                      recap: "The search index builds; ranking tweaks were waiting on a review of the results page.",
                      recapState: .stale, recapAt: ago(40), updated: ago(1),
                      lastAgent: "Re-running the indexer with the new weights.",
                      lastTool: "Bash · npm run build:search -- --weights title=3,body=1",
                      excerpt: [m("5a", .user, "go ahead with the new weights")]),
            // working: no recap yet
            BoardItem(id: 6, emoji: "🐢", title: "data-pipeline", context: nil, agent: "codex",
                      section: .working, working: true, recapState: .writing, updated: ago(0.1),
                      lastAgent: "Reading the ingestion config to see where the duplicates come from.",
                      lastTool: "Read · pipelines/ingest/config.yaml",
                      excerpt: [m("6a", .user, "why are there duplicate rows in the daily table?")]),
            // finished: unread, nothing left
            BoardItem(id: 7, emoji: "🐳", title: "marketing-site", context: "Fix the footer links", agent: "claude",
                      section: .finished, unread: true,
                      recap: "All 9 broken footer links are fixed and deployed to production; the link checker reports none left.",
                      next: "", recapState: .current, recapAt: ago(5), updated: ago(6),
                      lastAgent: "Done: all footer links fixed and deployed.",
                      excerpt: [m("7a", .user, "fix the footer links")]),
            // finished: the person's next step
            BoardItem(id: 8, emoji: "🦁", title: "desktop-app", context: "Crash on launch", agent: "claude",
                      section: .finished,
                      recap: "The launch crash is fixed in build 214, signed and installed locally; not released yet.",
                      next: "You: relaunch the app and check the crash is gone", recapState: .current,
                      recapAt: ago(25), updated: ago(26), lastAgent: "Build 214 is installed. Relaunch when you're ready.",
                      excerpt: [m("8a", .user, "it crashes on launch")]),
            // finished: waiting on someone else
            BoardItem(id: 9, emoji: "🐧", title: "support-inbox", context: "Refund for order 1042", agent: "claude",
                      section: .finished,
                      recap: "Refund request sent to the payment provider with the order details and receipts attached.",
                      next: "Waiting on the provider's reply, due within two business days", recapState: .current,
                      recapAt: ago(130), updated: ago(131), lastAgent: "Sent. They usually answer within two business days.",
                      excerpt: [m("9a", .user, "ask for the refund")]),
            // finished: nothing left, older
            BoardItem(id: 10, emoji: "🦜", title: "cli-tool", context: "Release 2.3", agent: "codex",
                      section: .finished,
                      recap: "Version 2.3 is tagged, published and announced in the changelog.",
                      next: "", recapState: .current, recapAt: ago(60 * 26), updated: ago(60 * 27),
                      lastAgent: "2.3 is out.", excerpt: [m("10a", .user, "ship 2.3")]),
            // finished: the recap call failed
            BoardItem(id: 11, emoji: "🐞", title: "game-prototype", context: "Physics tuning", agent: "claude",
                      section: .finished, recapState: .failed, updated: ago(48),
                      lastAgent: "I tuned gravity to 18 and jump to 7.5; it feels closer to the reference clip. Want me to try a coyote-time window next?",
                      excerpt: [m("11a", .user, "tune the jump")]),
            // finished: expanded, showing the last exchange
            BoardItem(id: 12, emoji: "🦩", title: "website-forms", context: "Validation messages", agent: "claude",
                      section: .finished,
                      recap: "Every form field now validates when it loses focus, with messages that say how to fix the entry.",
                      next: "You: review the new messages on the sign-up form", recapState: .current,
                      recapAt: ago(15), updated: ago(16),
                      lastAgent: "All fields validate on blur now. The sign-up form is the one to look at.",
                      lastTool: "Bash · npm test -- forms",
                      excerpt: [m("12a", .user, "make the validation messages say how to fix the input"),
                                m("12b", .tool, "Grep · validationMessage"),
                                m("12c", .tool, "Edit · src/forms/messages.ts"),
                                m("12d", .tool, "Bash · npm test -- forms"),
                                m("12e", .assistant, "All fields validate on blur now. The sign-up form is the one to look at.")]),
        ]
    }
}

/// The Chief screen in each state it can be in.
private struct QAChief: View {
    enum State: String, CaseIterable { case empty, writing, busy, asks, watching, slow, off, stuck, problem, combined, folder, live, history }
    let state: State
    let project: Bool
    let tabs: Bool
    @SwiftUI.State private var drafts = ChiefDrafts()

    private static let site = "github.com/infinitemachine/infinitemachineplatform", crm = "github.com/infinitemachine/infinite-machine-crm"

    private var snapshot: ChiefSnapshot {
        let now = Date().timeIntervalSince1970 * 1000, min = 60_000.0
        func job(_ id: String, _ prompt: String, _ key: String, _ status: String, agent: String = "claude", phone: Bool = false,
                 from: Double, to: Double = 0, says: String? = nil, pr: String? = nil) -> ChiefGoal {
            ChiefGoal(id: id, conversationId: phone ? "c-" + id : nil, title: prompt, prompt: prompt, projectKey: key, preferredRuntime: agent,
                      status: status, summary: says, prUrl: pr, createdAt: now - from * min, updatedAt: now - to * min)
        }
        func tab(_ id: Int, _ title: String, _ key: String, _ state: ChiefThreadState, _ runtime: ChiefRuntime = .claude, goal: String? = nil) -> ChiefThread {
            ChiefThread(id: "t\(id)", runtime: runtime, host: "knife-tab", nativeId: "\(id)", knifeTabId: 7_971_541 + id, goalId: goal, projectKey: key,
                        repoPath: goal.map { "/w/" + $0 } ?? "/Users/eddie/Code/active/" + (key as NSString).lastPathComponent, title: title, state: state)
        }
        var projects = [
            ChiefProjectIntegration(projectKey: Self.site, repoPath: "/Users/eddie/Code/active/infinitemachineplatform", repoName: "infinitemachineplatform"),
            ChiefProjectIntegration(projectKey: Self.crm, repoPath: "/Users/eddie/Code/active/infinite-machine-crm", repoName: "infinite-machine-crm"),
        ]
        // The old Chief's false alarms: never to be seen or counted
        let noise = (0..<376).map { ChiefDecision(id: "n\($0)", threadId: "t1", kind: .collision, title: "Checkout collision", detail: "Autopilot paused", actionJson: .init(type: "focus_tab", tabId: 1, projectKey: Self.site)) }
        var snap = ChiefSnapshot(ts: now, mode: state == .watching ? .shadow : state == .live ? .live : .jobs, knifeConnected: true, projects: projects, decisions: noise)
        if state == .empty || state == .writing { return snap }
        snap.threads = [tab(1, "Collapse and expand behavior", Self.site, .idle), tab(2, "Implement concept hearts and comments", Self.site, .waitingInput),
                        tab(3, "Sales report questions", Self.crm, .idle, .codex)]
        snap.recentAudit = [
            ChiefAuditEntry(id: 1, ts: now - 5 * min, mode: .jobs, goalId: "g3", action: "critic", reason: "", outcome: "applied"),
            ChiefAuditEntry(id: 2, ts: now - 7 * min, mode: .jobs, goalId: "g3", action: "verify", reason: "", outcome: "applied"),
            ChiefAuditEntry(id: 3, ts: now - 30 * min, mode: .jobs, goalId: "g3", action: "spawn", reason: "", outcome: "applied"),
            ChiefAuditEntry(id: 4, ts: now - 31 * min, mode: .jobs, goalId: "g3", action: "goal_queued", reason: "", outcome: "applied"),
            ChiefAuditEntry(id: 5, ts: now - 90 * min, mode: .shadow, threadId: "t1", action: "auto_approve", reason: "", outcome: "shadow_logged"),
        ]
        if state == .watching {
            snap.goals = [job("g0", "Make the hero image load faster", Self.site, "queued", agent: "auto", from: 3)]
            return snap
        }
        snap.goals = [
            job("g1", "Fix the date filter on the sales page", Self.crm, "running", from: 12),
            job("g2", "Write a test for the login form", Self.site, "verifying", agent: "codex", phone: true, from: 41),
            job("g3", "Put the comments under each concept in the right order", Self.site, "done", from: 34, to: 5, says: "Replies now sit under the comment they answer, newest last.", pr: "https://github.com/x/y/pull/1"),
        ]
        snap.threads += [tab(11, "w1", Self.crm, .working, goal: "g1"), tab(12, "w2", Self.site, .working, .codex, goal: "g2")]
        if [.busy, .slow, .off, .stuck, .asks].contains(state) {
            snap.goals.append(job("g4", "Change the share button in the app", Self.site, "needs_you", phone: true, from: 20))
            snap.questions = [ChiefQuestion(goalId: "g4", conversationId: "c-g4", messageId: "m1", text: "Should the button say Share or Send?", choices: ["Share", "Send"])]
        }
        if state == .asks {
            snap.goals += [job("g5", "Add a heart to each concept", Self.site, "needs_you", from: 60, says: "Each concept card has a heart that counts, and it stays after a reload."),
                           job("g6", "Speed up the orders page", Self.crm, "needs_you", from: 90), job("g7", "Email Joe the new prices", Self.crm, "needs_you", phone: true, from: 9),
                           job("g8", "Fix the login bug", "", "needs_you", from: 2), job("g9", "New header for the studio", Self.site, "failed", from: 200, to: 100, says: "The agent’s window was closed before anything was made.")]
            snap.threads += [tab(13, "Deploy the CRM", Self.crm, .waitingApproval), tab(14, "Pick the accent colour", Self.site, .waitingInput)]
            snap.questions.append(ChiefQuestion(goalId: "g7", conversationId: "c-g7", messageId: "m2", type: "approval", text: "Send this email?", exact: "To: Joe\nSubject: New prices\n\nHere is the 2027 list."))
            snap.decisions = noise + [
                ChiefDecision(id: "d1", threadId: "t13", kind: .hardStop, title: "x", detail: "vercel --prod --scope infinite-machine", actionJson: .init(type: "tab_key", tabId: 1)),
                ChiefDecision(id: "d2", goalId: "g5", kind: .readyToReview, title: "x", detail: "x", actionJson: .init(type: "create_pr", dir: "/w")),
                ChiefDecision(id: "d3", goalId: "g6", kind: .verifyFailed, title: "x", detail: "orders.test.ts: expected 20 rows, got 0\n1 of 48 tests failed", actionJson: .init(type: "retry_verify", dir: "/w")),
                ChiefDecision(id: "d4", threadId: "t14", kind: .productCall, title: "x", detail: "Which accent should the buttons use?", proposedAction: "The blue that the rest of the site uses.", actionJson: .init(type: "tab_type", tabId: 1)),
                ChiefDecision(id: "d5", goalId: "g8", kind: .productCall, title: "x", detail: "x"),
            ]
        }
        if state == .combined {
            projects[0].status = .green
            projects[0].mergedBranches = [.init(branch: "a", title: "Add a heart to each concept"), .init(branch: "b", title: "Put the comments in the right order")]
            snap.projects = projects
        }
        if state == .folder { snap.threads[0].state = .working; snap.threads[1].state = .working }
        return snap
    }

    var body: some View {
        let snap = snapshot
        let writing = Binding(get: { ChiefDrafts(job: "Fix the date filter on the sales page\nMake the hero image load faster on phones, where it now takes three seconds or more to show up at all") }, set: { _ in })
        if state == .history {
            ChiefHistory(snapshot: snap).background(Color(nsColor: .windowBackgroundColor))
        } else {
            ChiefFace(
                snapshot: snap, asks: snap.asks(), projectKey: project ? Self.site : nil,
                link: state == .slow ? .slow : state == .off ? .off : state == .stuck ? .stuck : .running,
                problem: state == .problem ? "That didn’t work: this project has no GitHub address yet." : nil,
                drafts: state == .writing ? writing : $drafts, showsTabs: tabs, actions: ChiefActions()
            )
        }
    }
}
