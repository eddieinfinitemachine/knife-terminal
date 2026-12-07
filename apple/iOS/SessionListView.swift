import SwiftUI
import UIKit
import KnifeKit

struct SessionListView: View {
    @EnvironmentObject var store: MirrorStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.horizontalSizeClass) private var hSize
    private var palette: KnifePalette { .resolve(scheme, contrast: contrast) }

    @State private var query = ""
    /// tab id → (isTool, preview text); rebuilt only when `store.tabs` changes.
    @State private var snippets: [String: (isTool: Bool, text: String)] = [:]
    @AppStorage(MirrorStore.alertsKey) private var pushAlerts = false
    /// Persisted across relaunches and live iPhone Duo compact ↔ regular fold transitions.
    @SceneStorage("knife.selectedSession") private var selected: String?
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var showNewRequest = false
    @State private var showSettings = false
    @State private var confirmCloseTab: MirroredTab?

    private var q: String { query.trimmingCharacters(in: .whitespaces).lowercased() }

    private var filteredTabs: [MirroredTab] {
        guard !q.isEmpty else { return store.tabs }
        return store.tabs.filter {
            $0.title.lowercased().contains(q)
                || ($0.cwd ?? "").lowercased().contains(q)
                || (snippets[$0.id]?.text.lowercased().contains(q) ?? false)
        }
    }

    private var closedProjects: [ProjectRef] {
        let closed = store.projects.filter { p in !store.tabs.contains { $0.cwd == p.path } }
        guard !q.isEmpty else { return closed }
        return closed.filter {
            $0.name.lowercased().contains(q)
                || $0.path.lowercased().contains(q)
                || ($0.description?.lowercased().contains(q) ?? false)
        }
    }

    // ─── Urgency Grouping: sessions that need you first ───

    private enum SessionGroup: String, CaseIterable {
        case needsYou = "Needs You"
        case working = "Working"
        case idle = "Idle"

        var symbol: String {
            switch self {
            case .needsYou: return "exclamationmark.circle.fill"
            case .working: return "bolt.fill"
            case .idle: return "moon.fill"
            }
        }
    }

    private func group(of tab: MirroredTab) -> SessionGroup {
        tab.attention ? .needsYou : (tab.working ? .working : .idle)
    }

    private var grouped: [(SessionGroup, [MirroredTab])] {
        SessionGroup.allCases.compactMap { g in
            let rows = filteredTabs
                .filter { group(of: $0) == g }
                .sorted { $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.order < $1.order }
            return rows.isEmpty ? nil : (g, rows)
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
        // - Compact (iPhone portrait, Duo outer 466×678, Split View half): single-column stack
        // - Regular (Duo inner portrait 669×951, Duo inner landscape, iPad): 2-pane sidebar + detail
        NavigationSplitView(columnVisibility: $columns) {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 250, ideal: 280, max: 330)
        } detail: {
            if let selected {
                SessionDetailView(tabRecordName: selected)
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
        }
        .onChange(of: hSize) { _, newSize in
            if newSize == .regular { autoSelectIfRegular() }
        }
        .onReceive(store.$tabs) { tabs in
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
        List(selection: $selected) {
            if showStatusBanner {
                Section {
                    statusBanner
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            }

            if !store.hasCompletedInitialSync && store.tabs.isEmpty {
                skeletonSection
            } else if !q.isEmpty && filteredTabs.isEmpty && closedProjects.isEmpty {
                Section {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            } else {
                if store.tabs.isEmpty {
                    emptySessionsSection
                } else {
                    ForEach(grouped, id: \.0) { group, rows in
                        Section {
                            ForEach(rows) { tab in
                                NavigationLink(value: tab.id) {
                                    SessionRow(
                                        tab: tab,
                                        repo: repo(of: tab),
                                        snippet: snippets[tab.id],
                                        machine: store.machines.count > 1 ? TabIds.machine(of: tab.tabId, among: store.machines) : nil,
                                        isSelected: hSize == .regular && selected == tab.id,
                                        palette: palette
                                    )
                                }
                                .adaptiveRowBackground(regular: hSize == .regular, color: palette.canvas)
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
                                        selected = tab.id
                                    } label: {
                                        Label("Open in Chat", systemImage: "bubble.left.and.text.bubble.right")
                                    }
                                    Button {
                                        store.uiState(for: tab.id).showTerminal = true
                                        selected = tab.id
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
                        } header: {
                            sectionHeader(group: group, count: rows.count)
                        }
                    }
                }

                if !closedProjects.isEmpty {
                    Section {
                        ForEach(closedProjects) { project in
                            ProjectRow(
                                project: project,
                                pending: store.pendingOpens.contains(project.path),
                                machines: store.machines,
                                palette: palette,
                                open: { agent in store.openProject(project, agent: agent) },
                                setRunOn: { tag in store.setRunOn(project, tag) }
                            )
                            .adaptiveRowBackground(regular: hSize == .regular, color: palette.canvas)
                        }
                    } header: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Projects")
                            Text("\(closedProjects.count)")
                                .monospacedDigit()
                                .foregroundStyle(palette.inkTertiary)
                            Spacer(minLength: 0)
                        }
                        .font(ui(12, bold: true, relativeTo: .caption))
                        .foregroundStyle(palette.inkSecondary)
                        .textCase(nil)
                    } footer: {
                        Text("Tap a project to open a Claude Code session on your Mac.")
                            .font(ui(12, relativeTo: .caption))
                            .foregroundStyle(palette.inkTertiary)
                    }
                }
            }
        }
        .applyAdaptiveListStyle(regular: hSize == .regular)
        .tint(palette.isDark ? KnifePalette.hex(0x434D85) : palette.accent)
        .scrollContentBackground(.hidden)
        .background(palette.canvas.ignoresSafeArea())
        .knifeScrollEdgeEffect()
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "Search sessions and projects")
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

    private func sectionHeader(group: SessionGroup, count: Int) -> some View {
        let accentColor: Color = switch group {
        case .needsYou: palette.attention
        case .working: palette.working
        case .idle: palette.inkSecondary
        }
        return HStack(spacing: 6) {
            Image(systemName: group.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accentColor)
                .accessibilityHidden(true)
            Text(group.rawValue)
                .foregroundStyle(group == .needsYou ? palette.attention : palette.inkSecondary)
            Text("\(count)")
                .monospacedDigit()
                .foregroundStyle(palette.inkTertiary)
            Spacer(minLength: 0)
        }
        .font(ui(12, bold: true, relativeTo: .caption))
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(group.rawValue), \(count) \(count == 1 ? "session" : "sessions")")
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

    private var skeletonSection: some View {
        Section {
            ForEach(0..<3, id: \.self) { _ in
                HStack(alignment: .top, spacing: 12) {
                    Circle()
                        .fill(palette.surfaceRaised)
                        .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 8) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.surfaceRaised)
                            .frame(width: 170, height: 15)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.surface)
                            .frame(maxWidth: .infinity)
                            .frame(height: 12)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.surface)
                            .frame(width: 90, height: 10)
                    }
                }
                .padding(.vertical, 8)
                .listRowBackground(palette.canvas)
            }
        } header: {
            Text("Syncing Sessions…")
                .font(ui(12, bold: true, relativeTo: .caption))
                .foregroundStyle(palette.inkTertiary)
                .textCase(nil)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Syncing sessions from your Mac")
    }

    private var emptySessionsSection: some View {
        Section {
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
            .padding(.vertical, 12)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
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
        if selected == tab.id { selected = nil }
        store.closeTab(tab)
    }

    private func configureDemoLaunchIfNeeded() {
        guard DemoData.enabled else { return }
        if DemoData.openTabIndex >= 0, DemoData.openTabIndex < DemoData.tabs.count {
            selected = DemoData.tabs[DemoData.openTabIndex].id
        } else if DemoData.openFirstTab, let first = DemoData.tabs.first {
            selected = first.id
        } else if hSize != .regular {
            selected = nil
        }
        if DemoData.showTerminal, let id = selected {
            store.uiState(for: id).showTerminal = true
        }
        if DemoData.showNewRequest { showNewRequest = true }
        if DemoData.showSettings { showSettings = true }
    }

    /// When unfolding to regular width (iPhone Duo inner / iPad), avoid showing an empty detail pane.
    private func autoSelectIfRegular(in list: [MirroredTab]? = nil) {
        guard hSize == .regular else { return }
        let tabs = list ?? store.tabs
        if let sel = selected, tabs.contains(where: { $0.id == sel }) { return }
        if let priority = tabs.first(where: { $0.attention })
            ?? tabs.first(where: { $0.working })
            ?? tabs.first {
            selected = priority.id
        }
    }

    private func repo(of tab: MirroredTab) -> String? {
        guard var cwd = tab.cwd, !cwd.isEmpty else { return nil }
        for marker in ["/.claude/worktrees/", "/.worktrees/"] {
            if let r = cwd.range(of: marker) { cwd = String(cwd[..<r.lowerBound]) }
        }
        let owner = store.projects
            .filter { cwd == $0.path || cwd.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
        let name = owner?.name ?? (cwd as NSString).lastPathComponent
        guard !name.isEmpty, name != "/" else { return nil }
        let title = tab.title.drop { !$0.isLetter && !$0.isNumber }
        return title.caseInsensitiveCompare(name) == .orderedSame ? nil : name
    }

    private func rebuildSnippets(_ tabs: [MirroredTab]) {
        var out: [String: (isTool: Bool, text: String)] = [:]
        for tab in tabs {
            guard let msgs = ChatTranscript.decode(tab.chat),
                  let last = msgs.last(where: { $0.kind == .assistant || $0.kind == .tool })
            else { continue }
            let raw: String
            if let firstQ = last.ask?.first {
                raw = firstQ.question
            } else {
                raw = last.text
            }
            let flat = raw
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "`", with: "")
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "#", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !flat.isEmpty else { continue }
            out[tab.id] = (last.kind == .tool, flat)
        }
        snippets = out
    }
}

private extension View {
    @ViewBuilder
    func applyAdaptiveListStyle(regular: Bool) -> some View {
        if regular {
            listStyle(.sidebar)
        } else {
            listStyle(.plain)
        }
    }

    @ViewBuilder
    func adaptiveRowBackground(regular: Bool, color: Color) -> some View {
        if regular {
            self
        } else {
            listRowBackground(color)
        }
    }
}

// ─── Session Row (Accessible, Optical Alignment, Never Color Alone) ───

struct SessionRow: View {
    let tab: MirroredTab
    var repo: String? = nil
    let snippet: (isTool: Bool, text: String)?
    var machine: String? = nil
    var isSelected: Bool = false
    let palette: KnifePalette
    @Environment(\.dynamicTypeSize) private var typeSize

    private var titleLines: Int { typeSize.isAccessibilitySize ? 4 : 2 }
    private var snippetLines: Int { typeSize.isAccessibilitySize ? 3 : 2 }
    private var primaryInk: Color { isSelected ? .white : palette.inkStrong }
    private var secondaryInk: Color { isSelected ? .white.opacity(0.86) : palette.inkSecondary }
    private var tertiaryInk: Color { isSelected ? .white.opacity(0.76) : palette.inkTertiary }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Leading status indicator optically aligned to first line's cap height
            statusGlyph
                .padding(.top, repo == nil ? 5 : 2)

            VStack(alignment: .leading, spacing: 4) {
                if let repo {
                    HStack(spacing: 5) {
                        Text(tab.emoji)
                            .font(.system(size: 12))
                            .accessibilityHidden(true)
                        Text(repo)
                            .font(ui(12, bold: true, relativeTo: .caption))
                            .foregroundStyle(secondaryInk)
                            .lineLimit(1)
                    }
                }

                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if repo == nil {
                        Text(tab.emoji)
                            .font(.system(size: 14))
                            .accessibilityHidden(true)
                    }
                    Text(tab.title)
                        .font(ui(16, bold: tab.attention || isSelected, relativeTo: .body))
                        .foregroundStyle(primaryInk)
                        .lineLimit(titleLines)
                }

                if let snippet {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        if snippet.isTool {
                            Image(systemName: ChatTimelineBuilder.symbol(forToolText: snippet.text))
                                .font(.system(size: 11))
                                .foregroundStyle(tertiaryInk)
                        }
                        Text(snippet.text)
                            .font(snippet.isTool ? mono(12, relativeTo: .caption) : ui(13, relativeTo: .footnote))
                            .foregroundStyle(secondaryInk)
                            .lineLimit(snippetLines)
                    }
                }

                HStack(spacing: 8) {
                    if tab.share != nil {
                        SessionStatusPill(kind: .shared, palette: palette)
                    }

                    Text(knifeRelativeTime(tab.updatedAt))
                        .font(ui(12, relativeTo: .caption))
                        .monospacedDigit()
                        .foregroundStyle(tertiaryInk)

                    if let machine, tab.share == nil {
                        Text("· \(machine)")
                            .font(ui(12, relativeTo: .caption))
                            .foregroundStyle(tertiaryInk)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 6)
        .padding(.leading, tab.attention && !isSelected ? 8 : 0)
        .overlay(alignment: .leading) {
            if tab.attention && !isSelected {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(palette.attention)
                    .frame(width: 3)
                    .padding(.vertical, 4)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowAccessibilityLabel)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if tab.attention {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isSelected ? .white : palette.attention)
                .frame(width: 14, height: 14)
        } else if tab.working {
            KnifePulseDot(color: isSelected ? .white : palette.working, size: 8, pulsing: true)
                .frame(width: 14, height: 14)
        } else {
            Circle()
                .fill(isSelected ? Color.white.opacity(0.8) : palette.inkTertiary.opacity(0.45))
                .frame(width: 7, height: 7)
                .frame(width: 14, height: 14)
        }
    }

    private var rowAccessibilityLabel: String {
        var parts: [String] = []
        if let repo { parts.append(repo) }
        parts.append(tab.title)
        if tab.attention { parts.append("needs your input") }
        else if tab.working { parts.append("working") }
        else { parts.append("idle") }
        if tab.share != nil { parts.append("shared session") }
        if let snippet { parts.append(snippet.text) }
        parts.append("updated \(knifeRelativeTime(tab.updatedAt))")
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
        HStack(spacing: 10) {
            Text(Emoji.forPath(project.path))
                .font(.system(size: 16))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(project.name)
                    .font(ui(15, bold: true, relativeTo: .body))
                    .foregroundStyle(palette.inkStrong)
                    .lineLimit(1)

                if let desc = project.description, !desc.isEmpty {
                    Text(desc)
                        .font(ui(13, relativeTo: .footnote))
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
            } else {
                Menu {
                    if !isCloud {
                        Button {
                            open("claude")
                        } label: {
                            Label("Open with Claude Code", systemImage: "terminal")
                        }
                        Button {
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
                    Image(systemName: isCloud ? "cloud" : "ellipsis.circle")
                        .font(.system(size: 18))
                        .foregroundStyle(palette.accent)
                        .frame(width: KnifeMetrics.minTouchTarget, height: KnifeMetrics.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Options for \(project.name)")
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if !pending && !isCloud {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                open("claude")
            }
        }
        .accessibilityHint(isCloud ? "Runs in the cloud Claude app" : "Double tap to open in Claude Code on your Mac")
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
