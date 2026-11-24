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
    @ViewBuilder var trailing: () -> Trailing
    @ObservedObject private var theme = AppModel.shared.theme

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
                        .foregroundStyle(theme.faint)
                        .padding(.trailing, folded == nil ? 8 : 6)
                }
                if let folded {
                    Text(folded ? "▸" : "▾").font(ui(8)).foregroundStyle(theme.faint).padding(.trailing, 8)
                }
                Text(heading ? title : title.uppercased())
                    .tracking(heading ? 0 : 0.8)
                    .foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.tail)
                if let count { Text(count).foregroundStyle(theme.faint).padding(.leading, 6) }
                Spacer(minLength: 0)
                trailing()
            }
            .font(heading ? ui(13, bold: true) : ui(10))
        }
        .padding(.horizontal, 12)
        .padding(.top, top)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
    }
}

extension ZachLabel where Trailing == EmptyView {
    init(number: Int? = nil, folded: Bool? = nil, title: String, count: String? = nil, top: CGFloat = 10, heading: Bool = false) {
        self.init(number: number, folded: folded, title: title, count: count, top: top, heading: heading) { EmptyView() }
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
    static let live = ZachInk.rgb(0x00FF57)
    static let subAgents = ZachInk.rgb(0x2F7BFF)
    static let shell = ZachInk.rgb(0xFFD400)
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
/// `key`: the dot key's smaller size (5, needs input 7).
struct ZachDot: View {
    let dot: TabDot
    var key = false

    var body: some View {
        let size: CGFloat = key ? 5 : 6
        switch dot {
        case .needsInput: Circle().fill(TabDot.live).frame(width: key ? 7 : 8, height: key ? 7 : 8)
        case .working: PulseDot(color: TabDot.live, size: size, pulsing: true)
        case .backgroundAgents: Circle().fill(TabDot.subAgents).frame(width: size, height: size)
        case .backgroundShell: Circle().fill(TabDot.shell).frame(width: size, height: size)
        case .idle: Circle().fill(TabDot.live).opacity(0.35).frame(width: size, height: size)
        case .dormant: Circle().strokeBorder(Color(nsColor: .tertiaryLabelColor), lineWidth: 1).frame(width: size, height: size)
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
struct ZachDotKey: View {
    @ObservedObject private var theme = AppModel.shared.theme

    var body: some View {
        ZachFlow(hSpacing: 9, vSpacing: 3) {
            item(ZachDot(dot: .idle, key: true), "idle")
            item(ZachDot(dot: .working, key: true), "working")
            item(ZachDot(dot: .needsInput, key: true), "input needed")
            item(HStack(spacing: 0) { // both background dots in one: sub-agents | shell
                Rectangle().fill(TabDot.subAgents)
                Rectangle().fill(TabDot.shell)
            }.frame(width: 5, height: 5).clipShape(Circle()), "background")
            item(ZachDot(dot: .dormant, key: true), "old")
        }
        .font(ui(9.5))
        .foregroundStyle(theme.faint)
        .padding(.horizontal, 12).padding(.top, 2).padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("sidebar dots — idle · working · input needed · background (blue: sub-agents, yellow: a shell command) · old: untouched for a day")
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
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - s.height) / 2), proposal: .unspecified)
                x += s.width + hSpacing
            }
            y += row.height + vSpacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for (i, v) in subviews.enumerated() {
            let s = v.sizeThatFits(.unspecified)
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

/// A tab row in the zach style: × on the left (shown on the active row and on hover), the age of a
/// dormant tab, the title right-aligned, the dot in a fixed right-hand column. No status words —
/// the dot says it — and no emoji (the repo header has it). inkActive: the active row is a solid
/// ink bar with paper text. Without zachDots the column holds the house dot.
struct ZachTabRow: View {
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
        let user = theme.user
        let ink = user.inkActive && active
        let paper = AnyShapeStyle(ZachInk.paper(dark: theme.isDark))
        HStack(spacing: 6) {
            Button(action: close) {
                Text("×").font(ui(user.chromeSizes ? 13 : 11))
                    .foregroundStyle(ink ? paper : active ? AnyShapeStyle(.primary) : theme.faint)
            }
            .buttonStyle(.plain)
            .opacity(active || hovering ? 1 : 0) // always laid out: nothing shifts when it shows
            .allowsHitTesting(active || hovering)
            if dormant, let last = tab.lastActivity {
                Text(RecentChats.age(last)).font(ui(user.chromeSizes ? 10.5 : 9))
                    .foregroundStyle(ink ? paper : theme.faint)
            }
            if tab.opts.guest != nil {
                Text(tab.opts.machine ?? "shared").font(mono(9)).foregroundStyle(ink ? paper : AnyShapeStyle(.secondary))
            }
            Spacer(minLength: 0)
            Text(name)
                .font(ui(user.chromeSizes ? 13 : 11, bold: active && !user.chromeSizes))
                .lineLimit(1).truncationMode(.tail)
                .foregroundStyle(ink ? paper : active ? theme.tabActive : theme.tabInactive)
            ZachDotColumn {
                if user.zachDots {
                    ZachDot(dot: tab.zachDot(dormant: dormant))
                } else {
                    PulseDot(color: tab.attention ? theme.attentionColor : (tab.working ? theme.accentColor : .clear),
                             size: 6, pulsing: tab.working && !tab.attention)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(ink ? ZachInk.ink(dark: theme.isDark) : active ? Color.primary.opacity(0.16) : Color.clear)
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

    /// Just the name: the context ("| …") isn't shown in this style (it's in the tooltip).
    private var name: String {
        groupName.map { TabGroups.label(title: tab.title, context: tab.context, groupName: $0).name } ?? tab.title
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
