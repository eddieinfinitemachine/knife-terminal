import SwiftUI
import UIKit
import KnifeKit

struct SessionListView: View {
    @EnvironmentObject var store: MirrorStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    private var palette: KnifePalette { .resolve(scheme, contrast: contrast) }

    @AppStorage(SessionTitles.key) private var titles = SessionTitles.right
    @State private var now = Date()
    @State private var query = ""
    /// tab id → searchable chat text; rebuilt only when `store.tabs` changes.
    @State private var searchSnippets: [String: String] = [:]
    @AppStorage(MirrorStore.alertsKey) private var pushAlerts = false
    @AppStorage(SessionGrouping.foldsKey) private var foldedRaw = ""
    /// Persisted across relaunches and live iPhone Duo compact ↔ regular fold transitions.
    @SceneStorage("knife.selectedSession") private var selected: String?
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar
    @State private var showNewRequest = false
    @State private var showSettings = false
    @State private var confirmCloseTab: MirroredTab?

    private var q: String { query.trimmingCharacters(in: .whitespaces).lowercased() }

    private var filteredTabs: [MirroredTab] {
        guard !q.isEmpty else { return store.tabs }
        let projects = store.projects
        return store.tabs.filter { tab in
            tab.title.lowercased().contains(q)
                || (tab.cwd ?? "").lowercased().contains(q)
                || SessionGrouping.repoInfo(for: tab, projects: projects).name.lowercased().contains(q)
                || (searchSnippets[tab.id]?.lowercased().contains(q) ?? false)
        }
    }

    private var tiers: [SessionTierSection] {
        SessionGrouping.buildTiers(tabs: filteredTabs, projects: store.projects, now: now)
    }

    private var closedProjects: [ProjectRef] {
        let projects = store.projects
        let openPaths = Set(store.tabs.compactMap { SessionGrouping.repoInfo(for: $0, projects: projects).path })
        let closed = projects.filter { !openPaths.contains($0.path) }
        guard !q.isEmpty else { return closed }
        return closed.filter {
            $0.name.lowercased().contains(q)
                || $0.path.lowercased().contains(q)
                || ($0.description?.lowercased().contains(q) ?? false)
        }
    }

    private var hasSyncIssue: Bool {
        store.offline || (store.syncError != nil && store.syncError != "Catching up…")
    }

    private var showStatusBanner: Bool {
        store.offline || store.syncError != nil || store.pendingJob || store.pendingInputCount > 0
    }

    var body: some View {
        // Pure size-class adaptive split view (no orientation hacks):
        // - Compact (iPhone portrait, Duo outer 466×678, Split View half): single-column push
        // - Regular (Duo inner portrait 669×951, Duo inner landscape, iPad): 2-pane sidebar + detail
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 260, ideal: 295, max: 350)
        } detail: {
            if let selected {
                SessionDetailView(tabRecordName: selected)
                    .id(selected)
            } else {
                emptyDetailView
            }
        }
        .navigationSplitViewStyle(.balanced)
        .tint(palette.accent)
        .onAppear {
            configureDemoLaunchIfNeeded()
            autoSelectIfRegular()
            rebuildSnippets(store.tabs)
            store.setViewing(selected)
        }
        .onChange(of: store.openRequest, initial: true) { _, id in
            guard let id else { return }
            selected = id
            compactColumn = .detail
            store.setViewing(id)
            store.openRequest = nil
        }
        .onChange(of: hSize) { _, newSize in
            if newSize == .regular {
                autoSelectIfRegular()
            } else if selected != nil && compactColumn != .detail {
                // Keep sidebar when user was already browsing sidebar; detail stays detail when folded from detail.
            }
        }
        .onChange(of: selected) { _, newSelection in
            store.setViewing(newSelection)
            let revealed = SessionGrouping.revealing(tabId: newSelection, in: tiers, folded: foldedRaw)
            if revealed != foldedRaw { foldedRaw = revealed }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { now = Date() }
        }
        .onReceive(store.$tabs) { tabs in
            now = Date()
            rebuildSnippets(tabs)
            if hSize == .regular { autoSelectIfRegular(in: tabs) }
        }
        .sheet(isPresented: $showNewRequest) {
            NewRequestSheet(palette: palette) { text in
                store.postJob(text)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSyncSheet(pushAlerts: $pushAlerts, palette: palette)
        }
        .confirmationDialog(
            "Close Running Session?",
            isPresented: Binding(
                get: { confirmCloseTab != nil },
                set: { if !$0 { confirmCloseTab = nil } }
            ),
            titleVisibility: .visible,
            presenting: confirmCloseTab
        ) { tab in
            Button("Close Session", role: .destructive) {
                close(tab)
                confirmCloseTab = nil
            }
            Button("Cancel", role: .cancel) {
                confirmCloseTab = nil
            }
        } message: { tab in
            Text("\"\(tab.title)\" is currently working on your Mac. Closing it stops the running task.")
        }
    }

    private var sidebarContent: some View {
        let currentTiers = tiers
        let showTierHeaders = SessionGrouping.showsTierHeaders(currentTiers)
        let folded = q.isEmpty ? SessionGrouping.foldedSet(foldedRaw) : Set<String>()
        let projectsSectionNumber: Int? = showTierHeaders ? (currentTiers.count + 1) : nil
        let activeMachines = Set(store.tabs.compactMap { TabIds.machine(of: $0.tabId, among: store.machines) })
        let showMachineBadge = activeMachines.count > 1

        return List {
            if !store.hasCompletedInitialSync && store.tabs.isEmpty {
                skeletonRows
            } else if !q.isEmpty && filteredTabs.isEmpty && closedProjects.isEmpty {
                ContentUnavailableView.search(text: query)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .zachListRow()
            } else {
                if !filteredTabs.isEmpty {
                    ZachDotKeyView(palette: palette)
                        .zachListRow()
                }

                if store.tabs.isEmpty {
                    emptySessionsRow
                } else {
                    ForEach(Array(currentTiers.enumerated()), id: \.element.id) { tierIdx, tierSection in
                        let tierFolded = showTierHeaders && folded.contains(tierSection.tier.foldKey)

                        if showTierHeaders {
                            ZachTierHeaderRow(
                                number: tierIdx + 1,
                                title: tierSection.tier.title,
                                count: tierSection.totalCount,
                                folded: tierFolded,
                                foldedDot: tierFolded ? tierSection.headerDot : nil,
                                isFirst: tierIdx == 0,
                                palette: palette,
                                onToggle: { toggleFold(tierSection.tier.foldKey) }
                            )
                            .contextMenu { foldAllMenu(tiers: currentTiers) }
                            .zachListRow()
                        }

                        if !tierFolded {
                            ForEach(Array(tierSection.repos.enumerated()), id: \.element.id) { repoIdx, group in
                                let groupFolded = folded.contains(group.id)
                                let isPendingOpen = group.repo.path.map { store.pendingOpens.contains($0) } ?? false

                                ZachRepoHeaderRow(
                                    group: group,
                                    folded: groupFolded,
                                    underTier: showTierHeaders && repoIdx == 0,
                                    pendingOpen: isPendingOpen,
                                    palette: palette,
                                    onToggle: { toggleFold(group.id) },
                                    onOpen: (group.repo.name == "jobs" ? nil : group.repo.path).map { path in
                                        { agent in store.openPath(path, name: group.repo.name, agent: agent) }
                                    }
                                )
                                .contextMenu {
                                    if group.repo.name != "jobs", let path = group.repo.path {
                                        Button {
                                            store.openPath(path, name: group.repo.name, agent: "agy")
                                        } label: {
                                            Label("New Antigravity Session", systemImage: "command")
                                        }
                                        Button {
                                            store.openPath(path, name: group.repo.name, agent: "claude")
                                        } label: {
                                            Label("New Claude Code Session", systemImage: "terminal")
                                        }
                                        Button {
                                            store.openPath(path, name: group.repo.name, agent: "codex")
                                        } label: {
                                            Label("New Codex Session", systemImage: "chevron.left.forwardslash.chevron.right")
                                        }
                                        Divider()
                                    }
                                    foldAllMenu(tiers: currentTiers)
                                }
                                .zachListRow()

                                if !groupFolded {
                                    ForEach(group.tabs) { tab in
                                        let isActiveBar = hSize == .regular && selected == tab.id
                                        let dot = SessionDotKind.of(tab: tab, tier: tierSection.tier)
                                        let machine = showMachineBadge
                                            ? TabIds.machine(of: tab.tabId, among: store.machines)
                                            : nil

                                        ZachSessionRow(
                                            tab: tab,
                                            displayTitle: SessionGrouping.rowTitle(for: tab, groupName: group.repo.name),
                                            repoName: group.repo.name,
                                            dot: dot,
                                            dormant: tierSection.tier == .dormant,
                                            machine: machine,
                                            isSelected: isActiveBar,
                                            palette: palette,
                                            onSelect: { select(tab) }
                                        )
                                        .zachListRow()
                                        .swipeActions(edge: .trailing, allowsFullSwipe: !tab.working) {
                                            Button(role: .destructive) {
                                                requestClose(tab)
                                            } label: {
                                                Label(tab.share == nil ? "Close" : "Leave",
                                                      systemImage: tab.share == nil ? "xmark.circle" : "rectangle.portrait.and.arrow.right")
                                            }
                                        }
                                        .contextMenu {
                                            Button {
                                                store.uiState(for: tab.id).showTerminal = false
                                                select(tab)
                                            } label: {
                                                Label("Open in Chat", systemImage: "bubble.left.and.text.bubble.right")
                                            }
                                            Button {
                                                store.uiState(for: tab.id).showTerminal = true
                                                select(tab)
                                            } label: {
                                                Label("Open in Terminal", systemImage: "apple.terminal")
                                            }
                                            Divider()
                                            Button(role: .destructive) {
                                                requestClose(tab)
                                            } label: {
                                                Label(tab.share == nil ? "Close Session" : "Leave Session",
                                                      systemImage: tab.share == nil ? "xmark.circle" : "rectangle.portrait.and.arrow.right")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if !closedProjects.isEmpty {
                    let projectsFolded = folded.contains(SessionGrouping.projectsFoldKey)

                    ZachTierHeaderRow(
                        number: projectsSectionNumber,
                        title: "PROJECTS",
                        count: closedProjects.count,
                        folded: projectsFolded,
                        foldedDot: nil,
                        isFirst: currentTiers.isEmpty,
                        palette: palette,
                        onToggle: { toggleFold(SessionGrouping.projectsFoldKey) }
                    )
                    .contextMenu { foldAllMenu(tiers: currentTiers) }
                    .zachListRow()

                    if !projectsFolded {
                        ForEach(Array(closedProjects.enumerated()), id: \.element.id) { idx, project in
                            VStack(spacing: 0) {
                                Rectangle()
                                    .fill(palette.hairline)
                                    .frame(height: 1)
                                    .padding(.horizontal, 16)
                                    .opacity(idx == 0 ? 0.65 : 1)
                                ProjectRow(
                                    project: project,
                                    pending: store.pendingOpens.contains(project.path),
                                    machines: store.machines,
                                    palette: palette,
                                    open: { agent in store.openProject(project, agent: agent) },
                                    setRunOn: { tag in store.setRunOn(project, tag) }
                                )
                                .padding(.horizontal, 16)
                            }
                            .zachListRow()
                        }

                        Text("Tap a project to open an Antigravity, Claude Code, or Codex session on your Mac.")
                            .font(ui(12, relativeTo: .caption))
                            .foregroundStyle(palette.inkTertiary)
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                            .padding(.bottom, 16)
                            .zachListRow()
                    }
                }

                // Bottom breathing room under the final row
                Color.clear
                    .frame(height: 20)
                    .zachListRow()
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 1)
        .scrollContentBackground(.hidden)
        .background(palette.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .top, spacing: 0) {
            if showStatusBanner {
                statusBanner
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(palette.canvas)
            }
        }
        .knifeScrollEdgeEffect()
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "Search sessions")
        .navigationTitle("Sessions")
        .navigationBarTitleDisplayMode(hSize == .regular ? .inline : .large)
        .toolbar {
            // Single primary action — high priority on iPhone Duo vertical side rail
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showNewRequest = true
                } label: {
                    Label("New Request", systemImage: "square.and.pencil")
                }
                .tint(palette.accent)
            }
            .inVerticalBar()
            .duoPriority(.high)

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showSettings = true
                } label: {
                    Label("Settings", systemImage: hasSyncIssue ? "exclamationmark.icloud" : "gearshape")
                }
                .foregroundStyle(hasSyncIssue ? palette.attention : palette.ink)
            }
            .inVerticalBar()
            .duoPriority(.automatic)
        }
        .refreshable {
            await store.refresh()
        }
    }

    @ViewBuilder
    private func foldAllMenu(tiers: [SessionTierSection]) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                foldedRaw = SessionGrouping.foldingAll(tiers, in: foldedRaw)
            }
        } label: {
            Label("Fold All Groups", systemImage: "rectangle.compress.vertical")
        }
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                foldedRaw = SessionGrouping.unfoldedAll
            }
        } label: {
            Label("Unfold All Groups", systemImage: "rectangle.expand.vertical")
        }
    }

    private func toggleFold(_ key: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            foldedRaw = SessionGrouping.toggledFold(key, in: foldedRaw)
        }
    }

    private func select(_ tab: MirroredTab) {
        selected = tab.id
        compactColumn = .detail
    }

    private var statusBanner: some View {
        HStack(spacing: 10) {
            if store.pendingJob {
                ProgressView().controlSize(.small)
                Text(store.pendingJobText.map { "Routing \"\($0)\" to Mac…" } ?? "Sending request to Mac…")
                    .font(ui(13, relativeTo: .footnote))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
            } else {
                Image(systemName: store.offline ? "wifi.slash" : (store.syncError == "Catching up…" ? "arrow.triangle.2.circlepath" : "exclamationmark.triangle.fill"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(store.syncError == "Catching up…" ? palette.working : palette.attention)

                Text(bannerText)
                    .font(ui(13, relativeTo: .footnote))
                    .foregroundStyle(palette.ink)
                    .lineLimit(2)

                Spacer(minLength: 4)

                if store.syncError != "Catching up…" {
                    Button("Retry") {
                        Task { await store.refresh() }
                    }
                    .font(ui(13, bold: true, relativeTo: .footnote))
                    .foregroundStyle(palette.accent)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(store.pendingJob || store.syncError == "Catching up…" ? palette.workingFill : palette.attentionFill)
        )
    }

    private var bannerText: String {
        if store.offline && store.pendingInputCount > 0 {
            return "Offline — \(store.pendingInputCount) queued"
        }
        if store.offline { return "Offline — showing cached sessions" }
        if let err = store.syncError { return err }
        return "Sending \(store.pendingInputCount) queued…"
    }

    @ViewBuilder
    private var skeletonRows: some View {
        VStack(alignment: .leading, spacing: 14) {
            Rectangle()
                .fill(palette.sectionRule.opacity(0.4))
                .frame(height: 1)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(palette.surfaceRaised)
                .frame(width: 96, height: 11)
            ForEach(0..<3, id: \.self) { idx in
                VStack(alignment: .leading, spacing: 10) {
                    Rectangle().fill(palette.hairline).frame(height: 1)
                    HStack(spacing: 8) {
                        Circle().fill(palette.surfaceRaised).frame(width: 16, height: 16)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(palette.surfaceRaised)
                            .frame(width: idx == 1 ? 140 : 108, height: 12)
                    }
                    HStack {
                        if titles == .right { Spacer() }
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(palette.surface)
                            .frame(width: idx == 0 ? 190 : 155, height: 14)
                        if titles == .left { Spacer() }
                        Circle().fill(palette.surfaceRaised).frame(width: 7, height: 7)
                    }
                    .padding(.leading, titles == .left ? 27 : 0)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Syncing sessions from your Mac")
        .zachListRow()
    }

    private var emptySessionsRow: some View {
        ContentUnavailableView {
            Label("No Active Sessions", systemImage: "terminal")
                .font(ui(18, bold: true, relativeTo: .headline))
                .foregroundStyle(palette.inkStrong)
        } description: {
            Text("Open Knife Terminal on your Mac to mirror live sessions here, or send a new request.")
                .font(ui(14, relativeTo: .subheadline))
                .foregroundStyle(palette.inkSecondary)
        } actions: {
            HStack(spacing: 12) {
                Button {
                    showNewRequest = true
                } label: {
                    Text("New Request")
                        .font(ui(14, bold: true, relativeTo: .subheadline))
                        .foregroundStyle(palette.canvas)
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)

                Button {
                    Task { await store.refresh() }
                } label: {
                    Text("Check Again")
                        .font(ui(14, relativeTo: .subheadline))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 16)
        .zachListRow()
    }

    private var emptyDetailView: some View {
        ContentUnavailableView {
            Label("Select a Session", systemImage: "apple.terminal")
                .font(ui(20, bold: true, relativeTo: .title3))
                .foregroundStyle(palette.inkStrong)
        } description: {
            Text("Choose an active session from the sidebar, or start a new request for your Mac.")
                .font(ui(15, relativeTo: .body))
                .foregroundStyle(palette.inkSecondary)
        } actions: {
            Button {
                showNewRequest = true
            } label: {
                Label("New Request", systemImage: "square.and.pencil")
                    .font(ui(15, bold: true, relativeTo: .body))
                    .foregroundStyle(palette.canvas)
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas.ignoresSafeArea())
    }

    // ─── Actions & Helpers ───

    private func requestClose(_ tab: MirroredTab) {
        if tab.working && tab.share == nil {
            confirmCloseTab = tab
        } else {
            close(tab)
        }
    }

    private func close(_ tab: MirroredTab) {
        let wasSelected = selected == tab.id
        store.closeTab(tab)
        if wasSelected {
            if hSize == .regular {
                selected = nil
                autoSelectIfRegular(in: store.tabs)
            } else {
                selected = nil
                compactColumn = .sidebar
            }
        }
    }

    private func configureDemoLaunchIfNeeded() {
        guard DemoData.enabled else { return }
        if DemoData.openTabIndex >= 0, DemoData.openTabIndex < DemoData.tabs.count {
            selected = DemoData.tabs[DemoData.openTabIndex].id
            compactColumn = .detail
        } else if DemoData.openFirstTab, let first = DemoData.tabs.first {
            selected = first.id
            compactColumn = .detail
        } else if hSize != .regular {
            selected = nil
            compactColumn = .sidebar
        }
        if DemoData.showTerminal, let id = selected {
            store.uiState(for: id).showTerminal = true
        }
        if DemoData.showNewRequest { showNewRequest = true }
        if DemoData.showSettings { showSettings = true }
    }

    /// When unfolding to regular width (iPhone Duo inner / iPad), avoid an empty detail pane.
    private func autoSelectIfRegular(in list: [MirroredTab]? = nil) {
        guard hSize == .regular else { return }
        let tabs = list ?? store.tabs
        if let sel = selected, tabs.contains(where: { $0.id == sel }) { return }
        let built = SessionGrouping.buildTiers(tabs: tabs, projects: store.projects)
        if let first = built.first?.repos.first?.tabs.first ?? tabs.first {
            selected = first.id
        }
    }

    private func rebuildSnippets(_ tabs: [MirroredTab]) {
        var out: [String: String] = [:]
        for tab in tabs {
            guard let msgs = ChatTranscript.decode(tab.chat),
                  let last = msgs.last(where: { $0.kind == .assistant || $0.kind == .tool })
            else { continue }
            let raw = last.ask?.first?.question ?? last.text
            let flat = raw
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !flat.isEmpty { out[tab.id] = flat }
        }
        searchSnippets = out
    }
}

private extension View {
    func zachListRow() -> some View {
        self
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

// ─── Zach Status Dots & Top Dot Key ───

struct ZachDotView: View {
    let kind: SessionDotKind
    let palette: KnifePalette
    var key: Bool = false
    var onInkBar: Bool = false

    var body: some View {
        let base: CGFloat = key ? 5.5 : 6.5
        switch kind {
        case .needsInput:
            let fill = (onInkBar && palette.isDark)
                ? KnifePalette.hex(0x00B843)
                : palette.dotNeedsInput
            Circle()
                .fill(fill)
                .frame(width: key ? 7.5 : 8.5, height: key ? 7.5 : 8.5)
        case .working:
            if key {
                Circle()
                    .fill(palette.dotWorking)
                    .frame(width: base, height: base)
            } else {
                KnifePulseDot(color: palette.dotWorking, size: 7, pulsing: true)
            }
        case .idle:
            Circle()
                .fill(onInkBar ? palette.inkBarText.opacity(0.65) : palette.dotIdle)
                .frame(width: base, height: base)
        case .dormant:
            Circle()
                .strokeBorder(
                    onInkBar ? palette.inkBarText.opacity(0.75) : palette.dotDormant,
                    lineWidth: key ? 1.1 : 1.25
                )
                .frame(width: base, height: base)
        }
    }
}

/// Fixed right-hand column so every row's status dot, and a right-aligned title's end, is on the exact same x axis.
struct ZachDotColumn<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        content()
            .frame(width: 18, height: 14, alignment: .center)
    }
}

/// Wrapping flow layout matching Mac `ZachFlow` so the dot key adapts cleanly at 200% Dynamic Type.
private struct ZachFlowLayout: Layout {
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
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                    proposal: .unspecified
                )
                x += size.width + hSpacing
            }
            y += row.height + vSpacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows = [Row()]
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let nextWidth = rows[rows.count - 1].items.isEmpty
                ? size.width
                : rows[rows.count - 1].width + hSpacing + size.width
            if nextWidth > width, !rows[rows.count - 1].items.isEmpty {
                rows.append(Row(items: [index], width: size.width, height: size.height))
            } else {
                rows[rows.count - 1].items.append(index)
                rows[rows.count - 1].width = nextWidth
                rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
            }
        }
        return rows
    }
}

/// Top dot key: `● idle  ● working  ● input needed  ○ old`.
struct ZachDotKeyView: View {
    let palette: KnifePalette

    var body: some View {
        ZachFlowLayout(hSpacing: 12, vSpacing: 5) {
            legendItem(.idle, "idle")
            legendItem(.working, "working")
            legendItem(.needsInput, "input needed")
            legendItem(.dormant, "old")
        }
        .font(ui(11, relativeTo: .caption2))
        .foregroundStyle(palette.inkTertiary)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Status key: gray dot idle, blue dot working, green dot input needed, hollow ring old")
    }

    private func legendItem(_ kind: SessionDotKind, _ label: String) -> some View {
        HStack(spacing: 5) {
            ZachDotView(kind: kind, palette: palette, key: true)
            Text(label)
                .lineLimit(1)
                .fixedSize()
        }
    }
}

// ─── Numbered Tier Header ("01 · ACTIVE 13") ───

struct ZachTierHeaderRow: View {
    let number: Int?
    let title: String
    let count: Int
    let folded: Bool
    let foldedDot: SessionDotKind?
    let isFirst: Bool
    let palette: KnifePalette
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            VStack(alignment: .leading, spacing: 0) {
                Rectangle()
                    .fill(palette.sectionRule)
                    .frame(height: 1)
                    .padding(.bottom, 8)

                HStack(spacing: 0) {
                    if let number {
                        Text(String(format: "%02d", number) + (folded ? "" : "\u{a0}·"))
                            .monospacedDigit()
                            .foregroundStyle(palette.inkTertiary)
                            .padding(.trailing, folded ? 6 : 8)
                    }
                    if folded {
                        Text("▸")
                            .font(ui(11, relativeTo: .caption2))
                            .foregroundStyle(palette.inkTertiary)
                            .padding(.trailing, 7)
                    }
                    Text(title)
                        .tracking(0.9)
                        .foregroundStyle(palette.inkStrong)
                        .lineLimit(1)
                    Text("\(count)")
                        .monospacedDigit()
                        .foregroundStyle(palette.inkTertiary)
                        .padding(.leading, 7)
                    Spacer(minLength: 8)
                    ZachDotColumn {
                        if let foldedDot {
                            ZachDotView(kind: foldedDot, palette: palette)
                        }
                    }
                }
                .font(ui(11, bold: true, relativeTo: .caption2))
            }
            .padding(.horizontal, 16)
            .padding(.top, isFirst ? 0 : 14)
            .padding(.bottom, 4)
            .frame(minHeight: 36, alignment: .bottom)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title.lowercased()), \(count) \(count == 1 ? "item" : "items")\(folded ? ", collapsed" : "")")
        .accessibilityHint("Double tap to \(folded ? "expand" : "collapse")")
    }
}

/// A folder's emoji or the SF Symbol for it (Settings › Appearance).
struct FolderIcon: View {
    let emoji: String
    @AppStorage(FolderIcons.key) private var icons = FolderIcons.emoji

    var body: some View {
        switch icons {
        case .emoji: Text(emoji)
        case .symbols: Image(systemName: Emoji.symbol(for: emoji))
        }
    }
}

// ─── Nested Repo Group Header ("🔪 knife-terminal 1  +") ───

struct ZachRepoHeaderRow: View {
    let group: SessionRepoGroup
    let folded: Bool
    let underTier: Bool
    let pendingOpen: Bool
    let palette: KnifePalette
    let onToggle: () -> Void
    let onOpen: ((String) -> Void)?

    private var showFoldedDot: Bool { folded && group.headerDot != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(palette.hairline)
                .frame(height: 1)
                .padding(.horizontal, 16)

            HStack(spacing: 0) {
                Button(action: onToggle) {
                    HStack(spacing: 7) {
                        FolderIcon(emoji: group.emoji)
                            .font(.system(size: 14))
                            .frame(width: 20, alignment: .center)
                            .accessibilityHidden(true)

                        Text(group.repo.name)
                            .font(ui(13, bold: false, relativeTo: .subheadline))
                            .foregroundStyle(palette.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(folded ? "▸ \(group.tabs.count)" : "\(group.tabs.count)")
                            .font(ui(12, relativeTo: .caption))
                            .monospacedDigit()
                            .foregroundStyle(palette.inkTertiary)

                        Spacer(minLength: 6)
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, onOpen == nil && !showFoldedDot ? 16 : 4)
                    .frame(minHeight: 38)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(group.repo.name), \(group.tabs.count) \(group.tabs.count == 1 ? "session" : "sessions")\(folded ? ", collapsed" : "")")
                .accessibilityHint("Double tap to \(folded ? "expand" : "collapse")")

                if let onOpen {
                    if pendingOpen {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: KnifeMetrics.minTouchTarget, height: KnifeMetrics.minTouchTarget)
                            .padding(.trailing, showFoldedDot ? 0 : 3)
                    } else {
                        Menu {
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                onOpen("agy")
                            } label: {
                                Label("New Antigravity Session", systemImage: "command")
                            }
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                onOpen("claude")
                            } label: {
                                Label("New Claude Code Session", systemImage: "terminal")
                            }
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                onOpen("codex")
                            } label: {
                                Label("New Codex Session", systemImage: "chevron.left.forwardslash.chevron.right")
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .regular))
                                .foregroundStyle(palette.inkTertiary)
                                .frame(width: KnifeMetrics.minTouchTarget, height: 38)
                                .contentShape(Rectangle())
                        }
                        // Center the 44 pt touch target on the exact 18 pt dot-column axis (25 pt from trailing edge)
                        .padding(.trailing, showFoldedDot ? 0 : 3)
                        .accessibilityLabel("New session in \(group.repo.name)")
                    }
                }

                if showFoldedDot, let dot = group.headerDot {
                    ZachDotColumn {
                        ZachDotView(kind: dot, palette: palette)
                    }
                    .padding(.trailing, 16)
                }
            }
        }
        .padding(.top, underTier ? 0 : 4)
    }
}

// ─── Session Row (Title Right-aligned or Under its Repo's Name, Dormant Age, Fixed Dot Column, Solid Ink Active Bar) ───

private struct ZachRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    let palette: KnifePalette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                isSelected
                    ? palette.inkBar
                    : (configuration.isPressed ? palette.surface.opacity(0.85) : Color.clear)
            )
    }
}

struct ZachSessionRow: View {
    let tab: MirroredTab
    let displayTitle: String
    let repoName: String
    let dot: SessionDotKind
    let dormant: Bool
    let machine: String?
    let isSelected: Bool
    let palette: KnifePalette
    let onSelect: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(SessionTitles.key) private var titles = SessionTitles.right

    private var titleLines: Int { typeSize.isAccessibilitySize ? 4 : 2 }

    private var titleColor: Color {
        if isSelected { return palette.inkBarText }
        if tab.attention { return palette.inkStrong }
        return dormant ? palette.inkSecondary : palette.ink
    }

    private var metaColor: Color {
        isSelected ? palette.inkBarText.opacity(0.72) : palette.inkTertiary
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .center, spacing: 8) {
                if titles == .right {
                    meta
                    Spacer(minLength: 8)
                    title
                } else {
                    title
                    Spacer(minLength: 0)
                    if dormant || tab.share != nil || machine != nil { meta } // empty, it would still take a gap from the title
                }

                ZachDotColumn {
                    ZachDotView(kind: dot, palette: palette, onInkBar: isSelected)
                }
            }
            // on the left, under the repo's name in ZachRepoHeaderRow: 16 + the icon's 20 + 7
            .padding(.leading, titles == .right ? 18 : 43)
            .padding(.trailing, 16)
            .padding(.vertical, 6)
            .frame(minHeight: KnifeMetrics.minTouchTarget)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(ZachRowButtonStyle(isSelected: isSelected, palette: palette))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var title: some View {
        Text(displayTitle)
            .font(ui(15, bold: isSelected || tab.attention, relativeTo: .body))
            .foregroundStyle(titleColor)
            .multilineTextAlignment(titles == .right ? .trailing : .leading)
            .lineLimit(titleLines)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Its age when dormant, and whose or which Mac's it is.
    private var meta: some View {
        HStack(spacing: 6) {
            if dormant, let last = tab.lastActivity ?? (tab.dormant == true ? nil : tab.updatedAt) {
                Text(SessionGrouping.compactAge(last))
                    .font(ui(12, relativeTo: .caption))
                    .monospacedDigit()
                    .foregroundStyle(metaColor)
                    .lineLimit(1)
                    .fixedSize()
            }
            if tab.share != nil {
                Text("shared")
                    .font(mono(11, relativeTo: .caption2))
                    .foregroundStyle(isSelected ? palette.inkBarText.opacity(0.8) : palette.accent)
                    .lineLimit(1)
                    .fixedSize()
            } else if let machine {
                Text(machine)
                    .font(mono(11, relativeTo: .caption2))
                    .foregroundStyle(metaColor)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private var accessibilityLabel: String {
        var parts = [repoName, displayTitle, dot.accessibilityName]
        if tab.share != nil { parts.append("shared") }
        if dormant, let last = tab.lastActivity ?? (tab.dormant == true ? nil : tab.updatedAt) {
            parts.append("updated \(SessionGrouping.compactAge(last)) ago")
        }
        return parts.joined(separator: ", ")
    }
}

// ─── Project Row (Description, Machine Tag, 44 pt Menu Control) ───

struct ProjectRow: View {
    let project: ProjectRef
    let pending: Bool
    let machines: [String]
    let palette: KnifePalette
    let open: (String) -> Void
    let setRunOn: (String?) -> Void

    private var isCloud: Bool { project.runOn == "cloud" }

    var body: some View {
        if pending {
            rowLabel
        } else {
            Menu {
                if !isCloud {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        open("agy")
                    } label: {
                        Label("Open with Antigravity", systemImage: "command")
                    }
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        open("claude")
                    } label: {
                        Label("Open with Claude Code", systemImage: "terminal")
                    }
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        open("codex")
                    } label: {
                        Label("Open with Codex", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                    Divider()
                }
                Menu {
                    Button {
                        setRunOn(nil)
                    } label: {
                        if project.runOn == nil { Label("Auto (Executor)", systemImage: "checkmark") }
                        else { Text("Auto (Executor)") }
                    }
                    ForEach(machines, id: \.self) { m in
                        Button {
                            setRunOn(m)
                        } label: {
                            if project.runOn == m { Label(m, systemImage: "checkmark") }
                            else { Text(m) }
                        }
                    }
                    Button {
                        setRunOn("cloud")
                    } label: {
                        if project.runOn == "cloud" { Label("Cloud (Claude App)", systemImage: "checkmark") }
                        else { Text("Cloud (Claude App)") }
                    }
                } label: {
                    Label("Run Jobs On", systemImage: "desktopcomputer")
                }
            } label: {
                rowLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel(project.name)
            .accessibilityHint(isCloud ? "Runs in the cloud Claude app. Opens options menu." : "Opens menu to launch Antigravity, Claude Code, or Codex on your Mac")
        }
    }

    private var rowLabel: some View {
        HStack(spacing: 10) {
            FolderIcon(emoji: Emoji.forPath(project.path))
                .font(.system(size: 15))
                .frame(width: 20, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(project.name)
                    .font(ui(14, bold: true, relativeTo: .body))
                    .foregroundStyle(palette.inkStrong)
                    .lineLimit(1)

                if let desc = project.description, !desc.isEmpty {
                    Text(desc)
                        .font(ui(12, relativeTo: .footnote))
                        .foregroundStyle(palette.inkSecondary)
                        .lineLimit(1)
                }

                if let target = project.runOn {
                    HStack(spacing: 4) {
                        Image(systemName: isCloud ? "cloud" : "desktopcomputer")
                            .font(.system(size: 10))
                        Text(target)
                            .font(ui(11, relativeTo: .caption2))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.inkTertiary)
                    .padding(.top, 1)
                }
            }

            Spacer(minLength: 8)

            if pending {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: KnifeMetrics.minTouchTarget, height: KnifeMetrics.minTouchTarget)
                    .padding(.trailing, -13)
            } else {
                Image(systemName: isCloud ? "cloud" : "plus")
                    .font(.system(size: isCloud ? 15 : 13, weight: .regular))
                    .foregroundStyle(palette.inkTertiary)
                    .frame(width: KnifeMetrics.minTouchTarget, height: KnifeMetrics.minTouchTarget)
                    .padding(.trailing, -13)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: KnifeMetrics.minTouchTarget, alignment: .leading)
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
    }
}

// ─── New Request Sheet (Focused Task, Starter Chips in Even Grid, Visible Dictation) ───

struct NewRequestSheet: View {
    let palette: KnifePalette
    let onSend: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var focused = true
    @State private var dictating = false
    @State private var dictationBase = ""
    @State private var dictationLast = ""

    private let starters: [(title: String, prompt: String, icon: String)] = [
        ("Review PRs", "Check open pull requests and summarize any blocking review comments.", "checklist"),
        ("Run Tests", "Run the test suite and fix any failing specs.", "checkmark.shield"),
        ("Check Status", "Summarize recent commits and open branches from today.", "clock.arrow.circlepath"),
        ("Fix a Bug", "Investigate the latest error logs and propose a minimal fix.", "wrench.and.screwdriver"),
    ]

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("What should your Mac work on?")
                                .font(ui(14, bold: true, relativeTo: .subheadline))
                                .foregroundStyle(palette.inkStrong)
                            Spacer(minLength: 0)
                            Button {
                                toggleDictation()
                            } label: {
                                Label(dictating ? "Stop" : "Dictate", systemImage: dictating ? "waveform.circle.fill" : "mic")
                                    .font(ui(13, bold: true, relativeTo: .footnote))
                                    .foregroundStyle(dictating ? palette.danger : palette.accent)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 34)
                                    .background(Capsule().fill(dictating ? palette.dangerFill : palette.accentFill))
                            }
                            .buttonStyle(KnifePressButtonStyle())
                        }

                        ComposeField(
                            text: $text,
                            focused: $focused,
                            placeholder: dictating ? "Listening…" : "Describe a task, fix, or question…",
                            maxLines: 8,
                            prose: true
                        ) {
                            submit()
                        }
                        .frame(minHeight: 96, alignment: .topLeading)
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(dictating ? palette.dangerFill.opacity(0.5) : palette.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(dictating ? palette.danger.opacity(0.6) : palette.hairline, lineWidth: 1)
                        )

                        Text("Routed automatically to the matching project and launched in a new job session on your Mac.")
                            .font(ui(12, relativeTo: .caption))
                            .foregroundStyle(palette.inkSecondary)
                    }

                    // Even 2-column grid (iPhone Duo hinge-safe)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Starter Prompts")
                            .font(ui(12, bold: true, relativeTo: .caption))
                            .foregroundStyle(palette.inkSecondary)

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                            ForEach(starters, id: \.title) { item in
                                Button {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    text = item.prompt
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Image(systemName: item.icon)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(palette.accent)
                                        Text(item.title)
                                            .font(ui(14, bold: true, relativeTo: .subheadline))
                                            .foregroundStyle(palette.inkStrong)
                                        Text(item.prompt)
                                            .font(ui(12, relativeTo: .caption))
                                            .foregroundStyle(palette.inkSecondary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                                    .padding(12)
                                    .background(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(palette.surface)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(palette.hairline, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(KnifePressButtonStyle())
                            }
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: KnifeMetrics.readableMaxWidth)
                .frame(maxWidth: .infinity)
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("New Request")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if dictating { Dictation.shared.stop() }
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        submit()
                    }
                    .font(ui(16, bold: true, relativeTo: .body))
                    .tint(palette.accent)
                    .disabled(!canSend)
                }
            }
            .onDisappear {
                if dictating { Dictation.shared.stop() }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func toggleDictation() {
        if dictating {
            Dictation.shared.stop()
            dictating = false
            return
        }
        dictationBase = text.isEmpty || text.hasSuffix(" ") ? text : text + " "
        dictationLast = text
        if Dictation.shared.start({ heard in
            guard text == dictationLast else { return }
            dictationLast = dictationBase + heard
            text = dictationLast
        }) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            dictating = true
        }
    }

    private func submit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if dictating {
            Dictation.shared.stop()
            dictating = false
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSend(trimmed)
        dismiss()
    }
}

// ─── Settings & Sync Sheet (Declutters the Primary Sessions List) ───

struct SettingsSyncSheet: View {
    @Binding var pushAlerts: Bool
    let palette: KnifePalette
    @EnvironmentObject var store: MirrorStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage(FolderIcons.key) private var folderIcons = FolderIcons.emoji
    @AppStorage(AppIconChoice.key) private var appIcon = AppIconChoice.standard
    @AppStorage(SessionTitles.key) private var titles = SessionTitles.right
    @AppStorage(TerminalKeys.key) private var terminalKeys = TerminalKeys.always

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(isOn: $pushAlerts) {
                        Text("Alert When a Session Needs You")
                            .font(ui(15, relativeTo: .body))
                    }
                    .tint(palette.accent)
                    .onChange(of: pushAlerts) { _, on in store.setAlerts(on) }
                } header: {
                    Text("Notifications")
                } footer: {
                    Text("When on, Knife sends a push notification when an agent asks a question or waits for permission. Silent background mirroring always stays active.")
                }

                Section("Appearance") {
                    Picker("Folder Icons", selection: $folderIcons) {
                        ForEach(FolderIcons.allCases, id: \.self) { Text($0.name) }
                    }
                    Picker("Session Titles", selection: $titles) {
                        ForEach(SessionTitles.allCases, id: \.self) { Text($0.name) }
                    }
                    Picker("Terminal Keys", selection: $terminalKeys) {
                        ForEach(TerminalKeys.allCases, id: \.self) { Text($0.name) }
                    }
                    Picker("App Icon", selection: $appIcon) {
                        ForEach(AppIconChoice.allCases, id: \.self) { Text($0.name) }
                    }
                    .onChange(of: appIcon) { _, icon in UIApplication.shared.setAlternateIconName(icon.asset) }
                }

                Section("Sync Status") {
                    LabeledContent("Last Sync") {
                        Text(store.lastSync.map { $0.formatted(date: .omitted, time: .shortened) } ?? "Never")
                            .monospacedDigit()
                            .foregroundStyle(palette.inkSecondary)
                    }

                    if let error = store.syncError {
                        LabeledContent("Status") {
                            Text(error)
                                .foregroundStyle(palette.attention)
                                .multilineTextAlignment(.trailing)
                        }
                    } else {
                        LabeledContent("Status") {
                            Label("Connected", systemImage: "checkmark.circle.fill")
                                .font(ui(14, relativeTo: .subheadline))
                                .foregroundStyle(palette.success)
                        }
                    }

                    if !store.machines.isEmpty {
                        LabeledContent("Connected Macs") {
                            Text(store.machines.joined(separator: ", "))
                                .foregroundStyle(palette.inkSecondary)
                        }
                    }

                    if store.pendingInputCount > 0 {
                        LabeledContent("Queued Messages") {
                            Text("\(store.pendingInputCount)")
                                .monospacedDigit()
                                .foregroundStyle(palette.attention)
                        }
                    }

                    Button {
                        Task { await store.refresh() }
                    } label: {
                        HStack {
                            Label("Sync Now", systemImage: "arrow.clockwise")
                            Spacer()
                            if store.isSyncing {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                }

                Section("About") {
                    LabeledContent("Version", value: appVersion)
                        .monospacedDigit()
                    Link(destination: URL(string: "https://cwandt.com")!) {
                        Label("cwandt.com", systemImage: "safari")
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .font(ui(16, bold: true, relativeTo: .body))
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
