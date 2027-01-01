import SwiftUI
import Combine
import KnifeKit

// The zach style's sidebar pieces (UserStyle.numberedLabels, sectionRules, …), from the approved
// mock ("Your pick", 2026-11-24). Only drawn where the profile turns the flag on; the house
// pieces in ContentView are left as they were.

/// The mock's ink and paper: the active row's bar and its text, and the rule over each section.
enum ZachInk {
    static func ink(dark: Bool) -> Color { dark ? rgb(0xE3E3E4) : rgb(0x111111) }
    static func paper(dark: Bool) -> Color { dark ? rgb(0x1B1D22) : rgb(0xFFFFFF) }
    /// The rule between repo groups: the sidebar's own separator.
    static let rule = Color.primary.opacity(0.12)

    static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
}

/// "01 · ACTIVE 7": a section header in the zach style. Uppercase and tracked, the number dimmed;
/// with `sectionRules` an ink rule over it. `folded` draws the fold arrow after the number
/// (prompts, clipboard, a folded tier); `heading` is the ★ heading (13 pt medium, a 2 pt rule).
struct ZachLabel<Trailing: View>: View {
    var number: Int? = nil
    var folded: Bool? = nil
    let title: String
    var count: String? = nil
    var top: CGFloat = 10
    var heading = false
    var scale: CGFloat = 1          // the board's text scale (View › Bigger Text); the sidebar's is 1
    @ViewBuilder var trailing: () -> Trailing
    @ObservedObject private var theme = AppModel.shared.theme
    @Environment(\.inSidebar) private var inSidebar

    private func type(_ size: CGFloat, bold: Bool = false) -> Font {
        inSidebar ? Typography.shared.sidebar(size, bold: bold) : ui(size, bold: bold)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if theme.user.sectionRules {
                Rectangle().fill(ZachInk.ink(dark: theme.isDark)).frame(height: heading ? 2 : 1)
                    .padding(.bottom, 5)
            }
            HStack(spacing: 0) {
                if let number {
                    // "01  ·" before a plain title; "03 ▸" before a foldable one
                    Text(String(format: "%02d", number) + (folded == nil ? "\u{a0}\u{a0}·" : ""))
                        .foregroundStyle(inSidebar ? Typography.shared.detailInk(theme.faint) : theme.faint)
                        .padding(.trailing, folded == nil ? 8 : 6)
                }
                if let folded {
                    Text(folded ? "▸" : "▾").font(type(8 * scale)).foregroundStyle(inSidebar ? Typography.shared.detailInk(theme.faint) : theme.faint).padding(.trailing, 8)
                }
                Text(heading ? title : title.uppercased())
                    .tracking(heading ? 0 : 0.8)
                    .foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.tail)
                if let count { Text(count).foregroundStyle(inSidebar ? Typography.shared.detailInk(theme.faint) : theme.faint).padding(.leading, 6) }
                Spacer(minLength: 0)
                trailing()
            }
            .font(heading ? type(13 * scale, bold: true) : type(10 * scale))
        }
        .padding(.horizontal, 12)
        .padding(.top, top)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
    }
}

extension ZachLabel where Trailing == EmptyView {
    init(number: Int? = nil, folded: Bool? = nil, title: String, count: String? = nil, top: CGFloat = 10, heading: Bool = false,
         scale: CGFloat = 1) {
        self.init(number: number, folded: folded, title: title, count: count, top: top, heading: heading, scale: scale) { EmptyView() }
    }
}

/// The number the next numbered section gets after PromptSections' (prompts, the repo's
/// prompts, the clipboard while it shows): the "projects" label below them reads it, so the
/// count follows what PromptSections actually draws.
struct NextSectionNumber: PreferenceKey {
    static let defaultValue = 0
    static func reduce(value: inout Int, nextValue: () -> Int) { value = max(value, nextValue()) }
}

// ─── Dots (UserStyle.zachDots) ───

extension TabDot {
    static let needsYou = ZachInk.rgb(0x00FF57)  // green means only this: the tab is waiting for you
    static let running = ZachInk.rgb(0x2F7BFF)   // blue, pulsing: the agent or its sub-agents are working
    static let shell = ZachInk.rgb(0xFFD400)
    static let quiet = Color(nsColor: .secondaryLabelColor) // grey, filled: idle (dormant is a ring)
}

extension TabModel {
    /// This tab's dot: needs input / working from the hooks, `background` as AppModel and the
    /// process scan fill it in, and whether it runs an agent at all (a plain shell gets none).
    /// Reads published values only: no process, no file.
    func zachDot(dormant: Bool) -> TabDot {
        TabDot.of(needsInput: attention || status == .needsInput, working: working || status == .working,
                  dormant: dormant, agent: !agents.isEmpty || sessionId != nil || status != .idle,
                  background: background)
    }
}

/// One dot, drawn the mock's way: 6 pt (needs input 8), a pulse while working, a ring when dormant.
/// Blue pulsing while the agent or its sub-agents work, green only when it needs you, yellow for a background
/// shell command, grey when idle.
/// `key`: the dot key's smaller size (5, needs input 7). `on`: the selected (ink) row's paper, for the idle
/// and dormant dots, which in grey all but vanish on the bar; the coloured dots carry on it as they are.
struct ZachDot: View {
    let dot: TabDot
    var key = false
    var on: Color? = nil

    var body: some View {
        let size: CGFloat = key ? 5 : 6
        switch dot {
        case .needsInput: Circle().fill(TabDot.needsYou).frame(width: key ? 7 : 8, height: key ? 7 : 8)
        case .working, .backgroundAgents: PulseDot(color: TabDot.running, size: size, pulsing: true)
        case .backgroundShell: Circle().fill(TabDot.shell).frame(width: size, height: size)
        case .idle: Circle().fill(on ?? TabDot.quiet).frame(width: size, height: size)
        case .dormant: Circle().strokeBorder(on ?? Color(nsColor: .tertiaryLabelColor), lineWidth: 1).frame(width: size, height: size)
        case .none: Color.clear.frame(width: size, height: size)
        }
    }
}

/// The fixed right-hand column a row's dot sits in, so titles end at the same x whatever the dot.
struct ZachDotColumn<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content().frame(width: 16, height: 8) }
}

/// A folded header's dot: the loudest of its tabs' (TabDot.header). It watches the tabs itself:
/// `background` changing doesn't regroup the sidebar, so nothing else would redraw the header.
struct ZachHeaderDot: View {
    let tabs: [TabModel]
    let dormant: Bool
    @State private var tick = 0

    var body: some View {
        let _ = tick
        ZachDot(dot: TabDot.header(tabs.map { $0.zachDot(dormant: dormant) }))
            .onReceive(Publishers.MergeMany(tabs.map(\.objectWillChange)).receive(on: DispatchQueue.main)) { _ in tick &+= 1 }
    }
}

/// One line (wrapping) at the top of the sidebar: what each dot means.
struct ZachDotKey: View, SidebarType {
    @ObservedObject private var theme = AppModel.shared.theme

    var body: some View {
        ZachFlow(hSpacing: 9, vSpacing: 3) {
            item(ZachDot(dot: .idle, key: true), "idle")
            item(ZachDot(dot: .working, key: true), "working")
            item(ZachDot(dot: .needsInput, key: true), "input needed")
            item(ZachDot(dot: .backgroundShell, key: true), "background") // sub-agents show as working
            item(ZachDot(dot: .dormant, key: true), "old")
        }
        .font(ui(9.5))
        .foregroundStyle(detailInk(theme.faint))
        .padding(.horizontal, 12).padding(.top, 2).padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("sidebar dots — idle · working (the agent or its sub-agents) · input needed · background: a shell command · old: untouched for a day")
    }

    private func item<D: View>(_ dot: D, _ label: String) -> some View {
        HStack(spacing: 4) { dot; Text(label).lineLimit(1).fixedSize() }
    }
}

/// Left-to-right, wrapping onto the next line when the width runs out.
struct ZachFlow: Layout {
    var hSpacing: CGFloat
    var vSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.map(\.height).reduce(0, +) + vSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.items {
                let s = size(subviews[i], width: bounds.width)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - s.height) / 2), proposal: ProposedViewSize(s))
                x += s.width + hSpacing
            }
            y += row.height + vSpacing
        }
    }

    /// Its natural size; one wider than the whole flow wraps inside itself.
    private func size(_ v: LayoutSubview, width: CGFloat) -> CGSize {
        let s = v.sizeThatFits(.unspecified)
        return s.width <= width ? s : v.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for (i, v) in subviews.enumerated() {
            let s = size(v, width: width)
            let extra = rows[rows.count - 1].items.isEmpty ? s.width : rows[rows.count - 1].width + hSpacing + s.width
            if extra > width, !rows[rows.count - 1].items.isEmpty {
                rows.append(Row(items: [i], width: s.width, height: s.height))
            } else {
                rows[rows.count - 1].items.append(i)
                rows[rows.count - 1].width = extra
                rows[rows.count - 1].height = max(rows[rows.count - 1].height, s.height)
            }
        }
        return rows
    }
}

// ─── Tab rows (UserStyle.rightTitles) ───

/// A tab row in the zach style: × on the left (shown on the active row and on hover), the written
/// status (WorkStatus; click to pick another), the age of a dormant tab, the title right-aligned,
/// the dot in a fixed right-hand column. The word says whose move it is, which the dot alone left
/// to memory; no emoji (the repo header has it). inkActive: the active row is a solid ink bar with
/// paper text. Without zachDots the column holds the house dot.
struct ZachTabRow: View, SidebarType {
    @ObservedObject var tab: TabModel
    @ObservedObject var theme = AppModel.shared.theme
    let active: Bool
    var groupName: String? = nil
    var dormant = false
    let activate: () -> Void
    let close: () -> Void
    let rename: () -> Void
    @State private var hovering = false

    var body: some View {
        let _ = Perf.tabRowBody()
        let user = theme.user
        let ink = user.inkActive && active
        let paper = AnyShapeStyle(ZachInk.paper(dark: theme.isDark))
        let small: CGFloat = user.chromeSizes ? 10.5 : 9
        HStack(spacing: 6) {
            Button(action: close) {
                Text("×").font(ui(user.chromeSizes ? 13 : 11))
                    .foregroundStyle(ink ? paper : active ? AnyShapeStyle(.primary) : detailInk(theme.faint))
            }
            .buttonStyle(.plain)
            .opacity(active || hovering ? 1 : 0) // always laid out: nothing shifts when it shows
            .allowsHitTesting(active || hovering)
            statusWord(size: small, ink: ink, paper: paper)
            if dormant, let last = tab.lastActivity {
                Text(RecentChats.age(last)).font(ui(small))
                    .foregroundStyle(ink ? paper : detailInk(theme.faint))
            }
            if tab.opts.guest != nil {
                Text(tab.opts.machine ?? "shared").font(mono(9)).foregroundStyle(ink ? paper : labelInk())
            }
            Spacer(minLength: 0)
            if tab.isWatcher {
                Image(systemName: Watcher.symbol).font(ui(small))
                    .foregroundStyle(ink ? paper : active ? theme.tabActive : labelInk(theme.tabInactive))
                    .accessibilityHidden(true)
            }
            Text(name)
                .font(ui(user.chromeSizes ? 13 : 11, bold: active && !user.chromeSizes))
                .lineLimit(1).truncationMode(.tail)
                .foregroundStyle(ink ? paper : active ? theme.tabActive : labelInk(theme.tabInactive))
            ZachDotColumn {
                if user.zachDots {
                    ZachDot(dot: tab.zachDot(dormant: dormant), on: ink ? ZachInk.paper(dark: theme.isDark) : nil)
                } else {
                    PulseDot(color: tab.attention ? theme.attentionColor : (tab.working ? theme.accentColor : .clear),
                             size: 6, pulsing: tab.working && !tab.attention)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true) // the status word's frame stretches to the row's height, no taller
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(ink ? ZachInk.ink(dark: theme.isDark) : active ? Typography.shared.sidebarSelection() : Color.clear)
        .overlay(alignment: .leading) {
            if active && !ink { Rectangle().fill(theme.accentColor).frame(width: 3) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // The second click of a double-click renames; the first already activated, which is harmless.
            if (NSApp.currentEvent?.clickCount ?? 1) > 1 { rename() } else { activate() }
        }
        .onHover { hovering = $0 }
        .help([tab.displayTitle, user.zachDots ? TabDot.backgroundHelp(tab.background) : nil].compactMap { $0 }.joined(separator: "\n"))
    }

    /// The word in a fixed column (the widest word's width), so the words line up row to row. Its
    /// hit area is the row's full height and at least 28 pt wide; a click opens the five as a pop-up
    /// and doesn't activate the tab. needs and review are the user's move, so they take the active
    /// title's colour; the rest the inactive title's. Not faint: at 9–10.5 pt that read at under 2:1.
    private func statusWord(size: CGFloat, ink: Bool, paper: AnyShapeStyle) -> some View {
        let s = tab.workStatus
        let loud = s == .needs || s == .review
        let width = WorkStatusWord.width(size: size)
        return Button { pick() } label: {
            Text(s.rawValue).font(ui(size))
                .foregroundStyle(ink ? paper : loud ? theme.tabActive : labelInk(theme.muted))
                .lineLimit(1).fixedSize()
                .frame(width: width, alignment: .leading)
                .frame(minWidth: 28, maxHeight: .infinity, alignment: .leading)
                .padding(.vertical, 4)              // the row's own padding: the hit area is the whole row's height
                .contentShape(Rectangle())
                .padding(.vertical, -4)
        }
        .buttonStyle(.plain)
        .help("\(s.meaning) · click to change")
        .accessibilityLabel("Status: \(s.rawValue)")
    }

    /// Built here, in the click, never in the body (the sidebar's rows are a measured hot path).
    private func pick() {
        let tab = tab
        PointerMenu.show(WorkStatus.allCases.map { s in (s.rawValue, { tab.moveWorkStatus(.picked(s)) }) },
                         checked: WorkStatus.allCases.firstIndex(of: tab.workStatus))
    }

    /// Just the name: the context ("| …") isn't shown in this style (it's in the tooltip).
    private var name: String {
        groupName.map { TabGroups.label(title: tab.title, context: tab.context, groupName: $0).name } ?? tab.title
    }
}

/// The column width for the status words: the widest of the five in the chrome font at `size`,
/// measured once per size rather than laid out on every row.
@MainActor
enum WorkStatusWord {
    private static var widths: [String: CGFloat] = [:]

    static func width(size: CGFloat) -> CGFloat {
        let font = Typography.shared.sidebarNSFont(size)
        let key = "\(font.fontName)|\(font.pointSize)"
        if let w = widths[key] { return w }
        // + 2: SwiftUI set "working" a point wider than AppKit measures it
        let w = ceil(WorkStatus.allCases.map { ($0.rawValue as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0) + 2
        widths[key] = w
        return w
    }
}

/// The row's right-click "Status" submenu: the five, the current one ticked. Its own view so it
/// watches the tab; the sidebar holding the menu doesn't.
struct WorkStatusMenu: View {
    @ObservedObject var tab: TabModel

    var body: some View {
        Picker("Status", selection: Binding(get: { tab.workStatus }, set: { tab.moveWorkStatus(.picked($0)) })) {
            ForEach(WorkStatus.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }
}

// ─── Chat header (UserStyle.chatHeader) ───

/// Above the terminal or chat: the repo (· the worktree's branch) small and uppercase over the
/// chat's title in large type. 48 pt with a hairline under it; the pane gets the rest. The repo
/// comes from the tab's group (worked out when its cwd changes); the branch is read from the
/// worktree's files off the main thread, again every 10 s for a checkout in place.
struct ZachChatHeader: View {
    @ObservedObject var tab: TabModel
    @ObservedObject private var theme = AppModel.shared.theme
    @State private var branch: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                if tab.repoGroup != .shell {
                    Text(([tab.repoGroup.name] + [branch].compactMap { $0 }).joined(separator: " · ").uppercased())
                        .font(ui(10.5)).tracking(0.84)
                        .foregroundStyle(theme.faint)
                        .lineLimit(1).truncationMode(.middle)
                }
                Text(TabGroups.label(title: tab.title, context: tab.context, groupName: tab.repoGroup.name).name)
                    .font(ui(20)).tracking(-0.2)
                    .foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.tail)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            Rectangle().fill(ZachInk.rule).frame(height: 1)
        }
        .frame(height: 48)
        .help(tab.displayTitle)
        .task(id: "\(tab.id)|\(tab.repoGroup.key)") {
            while !Task.isCancelled {
                let cwd = tab.currentCwd ?? tab.opts.cwd
                let now = await Task.detached { cwd.flatMap(WorktreeBranch.of) }.value
                guard !Task.isCancelled else { return }
                if now != branch { branch = now }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}
