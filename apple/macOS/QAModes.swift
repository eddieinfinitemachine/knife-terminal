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
//   Knife Terminal --qa rows <out.png> [--width N] [--dark|--light] [--scale S] -userStyle zach
//   Knife Terminal --qa usage <out.png> [--live] [--width N] [--dark|--light] [--scale S]
//   Knife Terminal --qa recap <transcript.jsonl>
//   Knife Terminal --qa new-project <out.png> [--live] [--query Q] [--dark|--light]   (the sidebar button and both sheets)
//   Knife Terminal --qa type <out.png> [--custom] [--clicks] [--dark|--light]   (sidebar, tab rows, a terminal, the typography panel)
//   Knife Terminal --qa sticky <out.png> [--replay raw.bytes --prompt "text"] [--width N] [--height N] [--dark|--light]   (the pinned prompt; clicks it too)
//   Knife Terminal --qa agy-titles     (AgyTitles.swift: every running agy's conversation and title)

@MainActor
enum QAModes {
    static func run(_ args: [String]) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let rest = Array(args.drop { $0 != "--qa" }.dropFirst())
        switch rest.first {
        case "board"?: exit(board(Array(rest.dropFirst())))
        case "chief"?: exit(chief(Array(rest.dropFirst()), projectScoped: false))
        case "chief-project"?: exit(chief(Array(rest.dropFirst()), projectScoped: true))
        case "rows"?: exit(rows(Array(rest.dropFirst())))
        case "team"?: exit(team(Array(rest.dropFirst())))
        case "usage"?: exit(usage(Array(rest.dropFirst())))
        case "recap"?: exit(recap(Array(rest.dropFirst())))
        case "agy-titles"?: exit(AgyTitles.qa())
        case "type"?: exit(typography(Array(rest.dropFirst())))
        case "sticky"?: exit(sticky(Array(rest.dropFirst())))
        case "new-project"?: exit(newProject(Array(rest.dropFirst())))
        default:
            print("usage: --qa board <out.png> [--width N] [--height N] [--dark|--light] [--scale S]\n       --qa chief <out.png> [--width N] [--height N] [--dark|--light] [--scale S]\n       --qa rows <out.png> [--width N] [--dark|--light] [--scale S] -userStyle zach\n       --qa recap <transcript.jsonl>\n       --qa new-project <out.png> [--live] [--query Q] [--dark|--light]\n       --qa agy-titles")
            exit(2)
        }
    }

    private static func value(_ flag: String, in args: [String]) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    // ─── chief ───

    private static func chief(_ args: [String], projectScoped: Bool) -> Int32 {
        guard let out = args.first, !out.hasPrefix("--") else { print("qa chief: give an output .png path"); return 2 }
        let width = value("--width", in: args).flatMap(Double.init) ?? 1280
        let height = value("--height", in: args).flatMap(Double.init) ?? 1080
        let scale = value("--scale", in: args).flatMap(Double.init) ?? 1
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let theme = AppModel.shared.theme
        print("qa chief: style \(theme.user.id), saved mode \(theme.mode.rawValue), isDark \(theme.isDark), scale \(scale), projectScoped \(projectScoped)")

        let size = NSSize(width: width, height: height)
        let host = NSHostingView(rootView: QAChief(projectScoped: projectScoped).environment(\.boardScale, scale).frame(width: size.width, height: size.height))
        return snapshot(host, size: size, to: out, label: "qa chief")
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
            (tab(8, "infrastructure-terraform-modules-shared-load-balancer-health-checks", .needs), false, false),
        ]
        for (t, _, _) in rows where t.opts.cmd != nil { print("qa rows: a fixture runs a command"); return 1 }
        rows[0].0.attention = true; rows[7].0.attention = true   // the dots match the words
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
            TabModel(id: 990_100 + id, opts: TabOptions(cwd: "/tmp/knife-qa/" + dir, title: dir, lastActivity: Date()))
        }
        let tabs = [tab(1, "email-tool"), tab(2, "whop-pos"), tab(3, "rocket-site"), tab(4, "robot")]
        defer { for t in tabs { t.terminate() } }
        tabs[0].status = .needsInput; tabs[1].working = true; tabs[2].context = "fix the footer"
        var p = Typography.Prefs()
        if args.contains("--custom") {
            p.sidebarFont = "Georgia"; p.sidebarScale = 16.0 / 11; p.sidebarDark = "#FFB454"; p.sidebarLight = "#7A3E00"
            p.termFont = "Menlo"; p.termDark = "#7CFC9A"; p.termLight = "#00521B"
            p.iconTint = "Teal"
            p.iconTints = [Typography.iconKey(tabs[0].opts.cwd): "Red", Typography.iconKey(tabs[1].opts.cwd): "#FF00FF"]
        }
        type.prefs = p
        let term = tabs[3].view
        theme.style(terminal: term)
        print("qa type: terminal \(term.font.fontName) \(term.font.pointSize) pt, text \(term.nativeForegroundColor.hex ?? "?"), dark \(theme.isDark)")
        print("qa type: \(Typography.families.count) fonts, \(Typography.monoFamilies.count) fixed-width")
        let controller = KnifeWindowController(bounds: NSRect(x: 0, y: 0, width: 400, height: 300))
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
            .foregroundStyle(type.sidebarText).environment(\.inSidebar, true)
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
        func event(_ kind: NSEvent.EventType, x: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: kind, location: NSPoint(x: x, y: 640 - 50), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func menu(x: CGFloat) -> NSMenu? {
            let e = event(.rightMouseDown, x: x)
            let m = host.hitTest(e.locationInWindow)?.menu(for: e) ?? host.menu(for: e)
            m?.update()
            return m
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

    // ─── new project ───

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

/// Chief view drawn from realistic multi-runtime fixtures (Claude, Antigravity, Codex) via ChiefContentFace.
private struct QAChief: View {
    let projectScoped: Bool
    @State private var goalPrompt = ""
    @State private var goalRepo = ""
    @State private var goalRuntime = "auto"
    @State private var runtimeFilter = "all"
    @State private var replyDrafts: [String: String] = [:]
    @State private var editingDecisionId: String? = nil

    private static let platformKey = "github.com/infinitemachine/infinitemachineplatform"

    private var fixtureSnapshot: ChiefSnapshot {
        let now = Date().timeIntervalSince1970 * 1000
        let projects: [ChiefProjectIntegration] = [
            ChiefProjectIntegration(
                projectKey: Self.platformKey,
                repoPath: "/Users/eddie/Code/active/anything-factory",
                repoName: "infinitemachineplatform",
                baseRef: "main",
                integrationBranch: "chief/integrate",
                integrationWorktree: "/Users/eddie/Code/.worktrees/anything-factory-chief-integrate",
                status: .green,
                mergedBranches: [
                    ChiefMergedBranch(branch: "chief/concept-hearts", goalId: "goal_p1", title: "Implement concept hearts and comments", headSha: "a1b2c3d", mergedAt: now - 180_000),
                    ChiefMergedBranch(branch: "chief/annotate-review", goalId: "goal_p2", title: "Review annotate comments", headSha: "d4e5f6a", mergedAt: now - 90_000),
                ],
                pendingBranches: [],
                overlapWarnings: [
                    ChiefFileOverlap(
                        file: "apps/studio/src/web/ConceptCard.tsx",
                        threads: [
                            ChiefOverlapThread(id: "local:agy:p1", title: "Implement concept hearts and comments", branch: "chief/concept-hearts", runtime: .agy),
                            ChiefOverlapThread(id: "local:claude:p2", title: "Explain faceted prow design concepts", branch: "chief/faceted-prow", runtime: .claude),
                        ]
                    ),
                ],
                lastVerifyOutput: "pnpm typecheck && pnpm test: 48/48 passed",
                activeThreadCount: 5,
                openDecisionCount: 1,
                updatedAt: now - 5_000
            ),
            ChiefProjectIntegration(
                projectKey: "github.com/infinitemachine/infinite-machine-crm",
                repoPath: "/Users/eddie/Code/active/infinite-machine-crm",
                repoName: "infinite-machine-crm",
                baseRef: "main",
                status: .idle,
                activeThreadCount: 1,
                openDecisionCount: 1,
                updatedAt: now - 30_000
            ),
        ]
        let threads: [ChiefThread] = [
            ChiefThread(
                id: "local:agy:p1", runtime: .agy, host: "knife-tab", nativeId: "p1",
                knifeTabId: 31, goalId: "goal_p1", projectKey: Self.platformKey,
                repoPath: "/Users/eddie/Code/.worktrees/anything-factory-chief-hearts",
                gitBranch: "chief/concept-hearts", title: "Implement concept hearts and comments",
                state: .working, autonomy: .auto, isFocused: false,
                lastChangeAt: now - 8_000, lastSummary: "Adding optimistic heart toggle + tests",
                spawnedByChief: true, updatedAt: now - 2_000
            ),
            ChiefThread(
                id: "local:claude:p2", runtime: .claude, host: "knife-tab", nativeId: "p2",
                knifeTabId: 32, goalId: "goal_p3", projectKey: Self.platformKey,
                repoPath: "/Users/eddie/Code/.worktrees/anything-factory-chief-prow",
                gitBranch: "chief/faceted-prow", title: "Explain faceted prow design concepts",
                state: .working, autonomy: .auto, isFocused: true,
                lastChangeAt: now - 3_000, lastSummary: "Updating walkthrough annotations",
                spawnedByChief: false, updatedAt: now - 1_000
            ),
            ChiefThread(
                id: "local:codex:p3", runtime: .codex, host: "standalone", nativeId: "p3",
                projectKey: Self.platformKey,
                repoPath: "/Users/eddie/Code/.worktrees/anything-factory-chief-annotate",
                gitBranch: "chief/annotate-review", title: "Review annotate comments",
                state: .done, autonomy: .auto, isFocused: false,
                lastChangeAt: now - 60_000, lastSummary: "Merged into chief/integrate (green)",
                spawnedByChief: true, updatedAt: now - 30_000
            ),
            ChiefThread(
                id: "local:claude:s1", runtime: .claude, host: "knife-tab", nativeId: "s1",
                knifeTabId: 12, goalId: "goal_1", projectKey: "github.com/infinitemachine/infinite-machine-crm",
                repoPath: "/Users/eddie/Code/active/infinite-machine-crm",
                gitBranch: "chief/fix-sales-filter", title: "infinite-machine-crm",
                state: .waitingApproval, autonomy: .auto, isFocused: false,
                lastChangeAt: now - 30_000, lastSummary: "Waiting on vercel --prod approval",
                spawnedByChief: true, updatedAt: now - 5_000
            ),
        ]
        let goals: [ChiefGoal] = [
            ChiefGoal(
                id: "goal_p1", title: "Implement concept hearts and comments",
                prompt: "Implement concept hearts and comments",
                projectKey: Self.platformKey, repoPath: "/Users/eddie/Code/active/anything-factory",
                preferredRuntime: "agy", verifyCmd: "pnpm test", status: "running",
                createdAt: now - 500_000, updatedAt: now - 10_000
            ),
            ChiefGoal(
                id: "goal_p2", title: "Review annotate comments",
                prompt: "Review annotate comments",
                projectKey: Self.platformKey, repoPath: "/Users/eddie/Code/active/anything-factory",
                preferredRuntime: "codex", verifyCmd: "pnpm test", status: "needs_you",
                createdAt: now - 400_000, updatedAt: now - 20_000
            ),
            ChiefGoal(
                id: "goal_1", title: "Fix sales page date range filter and run verify skill",
                prompt: "Fix sales page date range filter and run verify skill",
                projectKey: "github.com/infinitemachine/infinite-machine-crm",
                repoPath: "/Users/eddie/Code/active/infinite-machine-crm",
                preferredRuntime: "claude", verifyCmd: "pnpm test", status: "needs_you",
                createdAt: now - 600_000, updatedAt: now - 10_000
            ),
        ]
        let decisions: [ChiefDecision] = [
            ChiefDecision(
                id: "dec_p2", threadId: "local:codex:p3", goalId: "goal_p2", kind: .readyToReview,
                title: "anything-factory — ready to review (chief/annotate-review)",
                detail: "4 files changed (+94 / -22) · verify passed · cross-model critic (Claude): clean · integrated into chief/integrate (2 combined, green)",
                proposedAction: "Draft PR → main: fix: resolve annotate comment reply ordering",
                actionJson: ChiefActionSpec(type: "create_pr", dir: "/Users/eddie/Code/.worktrees/anything-factory-chief-annotate", projectKey: Self.platformKey, branch: "chief/annotate-review", baseRef: "main"),
                provenance: "ai_drafted", createdAt: now - 80_000
            ),
            ChiefDecision(
                id: "dec_1", threadId: "local:claude:s1", goalId: "goal_1", kind: .hardStop,
                title: "infinite-machine-crm — hard stop",
                detail: "vercel --prod --scope eddie-cohens-projects",
                proposedAction: "Approve production deploy or reply with preview flag",
                actionJson: ChiefActionSpec(type: "tab_key", tabId: 12, keys: "enter", projectKey: "github.com/infinitemachine/infinite-machine-crm"),
                provenance: "hard_stop", createdAt: now - 25_000
            ),
        ]
        let audit: [ChiefAuditEntry] = [
            ChiefAuditEntry(id: 1, ts: now - 15_000, mode: .live, threadId: "local:agy:p1", action: "overlap_notice", reason: "Coordinated sibling overlap on apps/studio/src/web/ConceptCard.tsx", outcome: "applied"),
            ChiefAuditEntry(id: 2, ts: now - 90_000, mode: .live, goalId: "goal_p2", action: "integrate_merge", reason: "Merged chief/annotate-review into chief/integrate (2 combined) — combined verify green", outcome: "applied"),
        ]
        return ChiefSnapshot(
            version: 1, ts: now, mode: .live, knifeConnected: true,
            maxConcurrentSpawned: 4, activeSpawnedCount: 3, focusedTabId: 32,
            knifeAppActive: true, projects: projects, goals: goals, threads: threads,
            decisions: decisions, recentAudit: audit
        )
    }

    var body: some View {
        ChiefContentFace(
            snapshot: fixtureSnapshot,
            selectedProjectKey: projectScoped ? Self.platformKey : nil,
            connected: true,
            starting: false,
            errorMessage: nil,
            orderedDecisionIds: fixtureSnapshot.decisions.map(\.id),
            knownRepos: ["/Users/eddie/Code/active/anything-factory", "/Users/eddie/Code/active/infinite-machine-crm"],
            goalPrompt: $goalPrompt,
            goalRepo: $goalRepo,
            goalRuntime: $goalRuntime,
            runtimeFilter: $runtimeFilter,
            replyDrafts: $replyDrafts,
            editingDecisionId: $editingDecisionId,
            actions: ChiefActions()
        )
    }
}
