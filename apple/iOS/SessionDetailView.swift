import SwiftUI
import UIKit
import KnifeKit
import PhotosUI
import Speech

struct SessionDetailView: View {
    let tabRecordName: String
    @EnvironmentObject var store: MirrorStore

    var body: some View {
        SessionDetailContent(tabRecordName: tabRecordName, uiState: store.uiState(for: tabRecordName))
    }
}

private struct SessionDetailContent: View {
    let tabRecordName: String
    @Bindable var uiState: SessionUIState
    @EnvironmentObject var store: MirrorStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    private var palette: KnifePalette { .resolve(scheme, contrast: contrast) }

    @State private var showUsage = false
    @State private var showFind = false
    @State private var findQuery = ""
    @State private var findHitIndex = 0
    @State private var terminalMatchCount = 0
    @State private var terminalNearBottom = true
    @State private var terminalScrollToken = 0
    @State private var remotePaging: RemotePageDirection?
    @State private var remotePagedUp = false
    @State private var remotePullHint: RemotePullHint?
    @State private var pinchBadgeSize: Int?
    @State private var hideTerminalPrompt = false

    @AppStorage("knife.mirrorSize") private var mirrorSize: Double = 13
    @AppStorage("knife.mirrorLayout") private var mirrorLayoutRaw: String = TerminalLayoutMode.readable.rawValue
    @AppStorage("chatZen") private var zen = false
    @AppStorage(TerminalKeys.key) private var terminalKeys = TerminalKeys.always
    @AppStorage(TerminalKeys.openKey) private var terminalKeysOpen = false

    private var mirrorLayout: TerminalLayoutMode {
        get { TerminalLayoutMode(rawValue: mirrorLayoutRaw) ?? .readable }
        nonmutating set { mirrorLayoutRaw = newValue.rawValue }
    }

    private var tab: MirroredTab? { store.tabs.first { $0.id == tabRecordName } }
    private var allMessages: [ChatMessage] {
        ChatTranscript.merged(known: uiState.held, tail: tab.flatMap { ChatTranscript.decode($0.chat) } ?? [])
    }

    private func pendingEchoes(_ tab: MirroredTab, _ msgs: [ChatMessage], terminal: Bool) -> [SentEcho] {
        let live = uiState.echoes.filter { $0.sent.timeIntervalSinceNow > -30 }
        guard !live.isEmpty else { return [] }
        if terminal {
            let screen = StyledScreen.decode(tab.styled)?.lines.map { $0.map(\.t).joined() }.joined(separator: "\n") ?? ""
            return live.filter { tab.updatedAt == $0.stamp || !screen.contains($0.text.prefix { $0 != "\n" }.prefix(16)) }
        }
        return live.filter { e in
            let since = msgs.firstIndex { $0.id == e.after }.map { msgs[($0 + 1)...] } ?? msgs[...]
            return !since.contains { $0.kind == .user && $0.text == e.text }
        }
    }

    private func screenPrompt(_ tab: MirroredTab) -> ScreenPrompt? {
        guard let screen = StyledScreen.decode(tab.styled) else { return nil }
        return ScreenPrompt.parse(screen.lines.map { $0.map(\.t).joined() }.joined(separator: "\n"))
    }

    private func liveAskId(in msgs: [ChatMessage]) -> String? {
        msgs.last { $0.ask != nil }.flatMap { $0.answers == nil ? $0.id : nil }
    }

    private var usageBars: [UsageBar] {
        tab.map { UsageBar.parse($0.styled) } ?? []
    }

    private var peakUsagePct: Int? {
        usageBars.map(\.pct).max()
    }

    private func chatMatches(in msgs: [ChatMessage]) -> [String] {
        let q = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return msgs.filter {
            $0.text.localizedCaseInsensitiveContains(q)
                || ($0.detail?.localizedCaseInsensitiveContains(q) ?? false)
        }.map(\.id)
    }

    var body: some View {
        let all = allMessages
        let hasEarlier = all.first?.id == ChatTranscript.earlierId
        let msgs = hasEarlier ? Array(all.dropFirst()) : all
        let hasChat = !msgs.isEmpty
        let showingTerminal = uiState.showTerminal || !hasChat
        let latestAssistant = msgs.last(where: { $0.kind == .assistant && $0.ask == nil })?.text

        Group {
            if let tab {
                if showingTerminal {
                    terminalView(tab, msgs)
                } else {
                    chatView(tab, msgs, earlier: hasEarlier && tab.share == nil)
                }
            } else {
                closedSessionView
            }
        }
        .background(palette.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .top, spacing: 0) {
            if let tab, hSize == .regular && vSize == .compact {
                duoLandscapeHeader(for: tab)
            }
        }
        .navigationTitle(tab.map(\.title) ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
        .duoPrefersToolbarItems()
        .onAppear {
            uiState.held = allMessages
            if let tab { store.markSeen(tab) }
            if DemoData.enabled {
                if DemoData.showTerminal { uiState.showTerminal = true }
                if DemoData.showUsage { showUsage = true }
            }
        }
        .onChange(of: tab?.chat) { _, _ in
            uiState.held = allMessages
        }
        .onChange(of: tab?.attention ?? false) { _, waiting in
            if waiting, let tab { store.markSeen(tab) }
        }
        .onChange(of: findQuery) { _, _ in
            findHitIndex = 0
        }
        .toolbar {
            if let tab {
                ToolbarItem(placement: .principal) {
                    titleHeader(for: tab)
                }

                // Keep top-trailing bar to max 2 controls so the session title ALWAYS stays legible:
                // - Sessions with chat: [Chat/Terminal toggle | Overflow]
                // - Terminal-only sessions (agy / shell): [Display Options | Overflow]
                if hasChat {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            uiState.showTerminal.toggle()
                        } label: {
                            Label(
                                uiState.showTerminal ? "Show Chat" : "Show Terminal",
                                systemImage: uiState.showTerminal ? "bubble.left.and.text.bubble.right" : "apple.terminal"
                            )
                        }
                        .accessibilityHint("Switches between conversation view and terminal mirror")
                    }
                    .inVerticalBar()
                    .duoPriority(.high)
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        displayOptionsMenu
                    }
                    .inVerticalBar()
                    .duoPriority(.high)
                }

                secondaryToolbar(tab: tab, hasChat: hasChat, showingTerminal: showingTerminal, latestAssistant: latestAssistant)
            }
        }
        .sheet(isPresented: $showUsage) {
            UsageLimitsSheet(bars: usageBars, palette: palette)
        }
        .sensoryFeedback(.success, trigger: tab?.working ?? false) { was, now in was && !now }
        .sensoryFeedback(.warning, trigger: tab?.attention ?? false) { was, now in !was && now }
    }

    private var displayOptionsMenu: some View {
        Menu {
            Picker("Layout", selection: Binding(get: { mirrorLayout }, set: { mirrorLayout = $0 })) {
                ForEach(TerminalLayoutMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            }
            if mirrorLayout != .fitWidth {
                Picker("Text Size", selection: $mirrorSize) {
                    Text("Small (10 pt)").tag(10.0)
                    Text("Medium (13 pt)").tag(13.0)
                    Text("Large (16 pt)").tag(16.0)
                }
            }
        } label: {
            Label("Display Options", systemImage: "textformat.size")
        }
    }

    @ToolbarContentBuilder
    private func secondaryToolbar(tab: MirroredTab, hasChat: Bool, showingTerminal: Bool, latestAssistant: String?) -> some ToolbarContent {
        let usageLabel = peakUsagePct.map { "Usage Limits (\($0)%)" } ?? "Usage Limits"

        if #available(iOS 27.0, *) {
            ToolbarOverflowMenu {
                Button {
                    showFind.toggle()
                    if !showFind { findQuery = "" }
                } label: {
                    Label(showFind ? "Hide Find" : "Find in Session", systemImage: "magnifyingglass")
                }

                if hasChat && !showingTerminal {
                    Button { zen.toggle() } label: {
                        Label(zen ? "Zen Mode: On" : "Zen Mode", systemImage: zen ? "leaf.fill" : "leaf")
                    }
                }

                if showingTerminal && hasChat {
                    displayOptionsMenu
                }

                Button { showUsage = true } label: {
                    Label(usageLabel, systemImage: "gauge.with.needle")
                }

                if showingTerminal {
                    Button { copyTerminalScreen(tab) } label: {
                        Label("Copy Screen Text", systemImage: "doc.on.doc")
                    }
                } else if let reply = latestAssistant {
                    Button {
                        UIPasteboard.general.string = reply
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Label("Copy Latest Reply", systemImage: "doc.on.doc")
                    }
                }

                Button { Task { await store.refresh() } } label: {
                    Label("Sync Now", systemImage: "arrow.clockwise")
                }

                if tab.working {
                    Divider()
                    Button(role: .destructive) { stopAgent(tab) } label: {
                        Label("Stop Agent", systemImage: "stop.circle")
                    }
                }
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showFind.toggle()
                        if !showFind { findQuery = "" }
                    } label: {
                        Label(showFind ? "Hide Find" : "Find in Session", systemImage: "magnifyingglass")
                    }

                    if hasChat && !showingTerminal {
                    Button { zen.toggle() } label: {
                        Label(zen ? "Zen Mode: On" : "Zen Mode", systemImage: zen ? "leaf.fill" : "leaf")
                    }
                }

                if showingTerminal && hasChat {
                        displayOptionsMenu
                    }

                    Button { showUsage = true } label: {
                        Label(usageLabel, systemImage: "gauge.with.needle")
                    }

                    if showingTerminal {
                        Button { copyTerminalScreen(tab) } label: {
                            Label("Copy Screen Text", systemImage: "doc.on.doc")
                        }
                    } else if let reply = latestAssistant {
                        Button {
                            UIPasteboard.general.string = reply
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            Label("Copy Latest Reply", systemImage: "doc.on.doc")
                        }
                    }

                    Button { Task { await store.refresh() } } label: {
                        Label("Sync Now", systemImage: "arrow.clockwise")
                    }

                    if tab.working {
                        Divider()
                        Button(role: .destructive) { stopAgent(tab) } label: {
                            Label("Stop Agent", systemImage: "stop.circle")
                        }
                    }
                } label: {
                    Label("More Actions", systemImage: "ellipsis.circle")
                }
            }
            .inVerticalBar()
            .duoPriority(.automatic)
        }
    }

    private func copyTerminalScreen(_ tab: MirroredTab) {
        guard let screen = StyledScreen.decode(tab.styled) else { return }
        UIPasteboard.general.string = TerminalScreenFormatter.plainText(screen)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func duoLandscapeHeader(for tab: MirroredTab) -> some View {
        let repo = SessionGrouping.repoInfo(for: tab, projects: store.projects)
        let title = SessionGrouping.rowTitle(for: tab, groupName: repo.name)
        let subtitle = repo.name == "shell" ? nil : repo.name
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if tab.attention {
                    Circle()
                        .fill(palette.dotNeedsInput)
                        .frame(width: 8, height: 8)
                } else if tab.working {
                    KnifePulseDot(color: palette.dotWorking, size: 7, pulsing: true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    if let subtitle {
                        Text(subtitle.uppercased())
                            .font(ui(11, bold: false, relativeTo: .caption2))
                            .tracking(0.8)
                            .foregroundStyle(palette.inkTertiary)
                            .lineLimit(1)
                    }
                    Text(title)
                        .font(ui(16, bold: true, relativeTo: .headline))
                        .foregroundStyle(palette.inkStrong)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(palette.canvas)

            Rectangle()
                .fill(palette.hairline)
                .frame(height: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(titleAccessibilityLabel(title: title, folder: subtitle, tab: tab))
    }

    private func titleHeader(for tab: MirroredTab) -> some View {
        let repo = SessionGrouping.repoInfo(for: tab, projects: store.projects)
        let title = SessionGrouping.rowTitle(for: tab, groupName: repo.name)
        let subtitle = repo.name == "shell" ? nil : repo.name
        return VStack(spacing: 1) {
            HStack(spacing: 6) {
                if tab.attention {
                    Circle()
                        .fill(palette.dotNeedsInput)
                        .frame(width: 8, height: 8)
                        .accessibilityLabel("Needs input")
                } else if tab.working {
                    KnifePulseDot(color: palette.dotWorking, size: 7, pulsing: true)
                        .accessibilityLabel("Working")
                }
                Text(title)
                    .font(ui(15, bold: true, relativeTo: .headline))
                    .foregroundStyle(palette.inkStrong)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(ui(11, relativeTo: .caption2))
                    .foregroundStyle(palette.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(titleAccessibilityLabel(title: title, folder: subtitle, tab: tab))
    }

    private func titleAccessibilityLabel(title: String, folder: String?, tab: MirroredTab) -> String {
        var parts = [title]
        if let folder, !folder.isEmpty { parts.append("in \(folder)") }
        if tab.attention { parts.append("needs input") }
        else if tab.working { parts.append("working") }
        return parts.joined(separator: ", ")
    }

    private var closedSessionView: some View {
        ContentUnavailableView {
            Label("Session Closed", systemImage: "terminal")
                .font(ui(19, bold: true, relativeTo: .title3))
                .foregroundStyle(palette.inkStrong)
        } description: {
            Text("This session was closed on your Mac. Pick another active session or reopen its project from the list.")
                .font(ui(15, relativeTo: .body))
                .foregroundStyle(palette.inkSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // ─── Chat View (Rich Markdown + Tool Ledger + Smart Scroll Anchoring + Find) ───

    private func chatView(_ tab: MirroredTab, _ msgs: [ChatMessage], earlier: Bool) -> some View {
        let echoes = pendingEchoes(tab, msgs, terminal: false)
        let zenActive = zen && !showFind
        let visibleMsgs = zenActive ? ChatTranscript.zen(msgs, working: tab.working) : msgs
        let activeTool = (tab.working && !zenActive) ? visibleMsgs.last.flatMap { $0.kind == .tool ? $0 : nil } : nil
        let timelineMsgs = activeTool != nil ? Array(visibleMsgs.dropLast()) : visibleMsgs
        let items = ChatTimelineBuilder.build(messages: timelineMsgs, echoes: echoes)
        let activeAskId = liveAskId(in: msgs)
        let prompt = activeAskId == nil ? screenPrompt(tab) : nil
        let model = msgs.last { $0.model != nil }?.model
        let hits = showFind ? chatMatches(in: timelineMsgs) : []
        let safeHitIndex = hits.isEmpty ? 0 : ((findHitIndex % hits.count) + hits.count) % hits.count
        let activeHitID = hits.isEmpty ? nil : hits[safeHitIndex]

        return ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if store.offline || store.pendingInputCount > 0 {
                            inlineConnectionStrip
                        }

                        if earlier {
                            let asking = uiState.askedEarlier.map { $0.timeIntervalSinceNow > -10 } ?? false
                            Button {
                                uiState.askedEarlier = Date()
                                store.askEarlier(tab)
                            } label: {
                                Text(asking ? "Asking your Mac…" : "Load Earlier Messages")
                                    .font(ui(13, bold: true, relativeTo: .footnote))
                                    .foregroundStyle(palette.accent)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                            .disabled(asking)
                        }

                        ForEach(items) { item in
                            let isHit = itemMatches(item, hitID: activeHitID)
                            timelineItemView(item, tab: tab, activeAskId: activeAskId)
                                .padding(isHit ? 6 : 0)
                                .background(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(isHit ? palette.attentionFill : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(isHit ? palette.attention : Color.clear, lineWidth: 1.5)
                                )
                                .id(item.id)
                                .trackVisibleAnchor(id: item.id, uiState: uiState)
                        }

                        if let prompt {
                            let key = promptKey(prompt)
                            PermissionPromptCard(
                                prompt: prompt,
                                answered: uiState.isPromptAnswered(key, stamp: tab.updatedAt),
                                palette: palette,
                                onPick: { idx in
                                    uiState.markPromptAnswered(key, stamp: tab.updatedAt)
                                    store.send("\(idx + 1)", to: tab)
                                },
                                onMultiSubmit: {
                                    uiState.markPromptAnswered(key, stamp: tab.updatedAt)
                                    store.send(ScreenPrompt.multiSelectSubmit, to: tab)
                                }
                            )
                            .id("prompt-card")
                        }

                        if tab.working {
                            LiveWorkingBar(activeTool: activeTool, palette: palette) {
                                stopAgent(tab)
                            }
                            .id("working-bar")
                        }

                        Color.clear
                            .frame(height: 4)
                            .id("chat-bottom")
                            .onAppear {
                                uiState.isNearBottom = true
                                uiState.hasUnreadBelow = false
                            }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(maxWidth: KnifeMetrics.readableMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .knifeScrollEdgeEffect()
                .scrollDismissesKeyboard(.interactively)
                .defaultScrollAnchor(.bottom)
                .trackBottomAnchor(uiState: uiState)
                .onAppear {
                    restoreChatAnchor(proxy: proxy)
                }
                .onChange(of: hSize) { _, _ in
                    DispatchQueue.main.async {
                        restoreChatAnchor(proxy: proxy)
                    }
                }
                .onChange(of: items.first?.id ?? "") { was, _ in
                    // Earlier messages arrived above: keep the reader anchored where they were
                    uiState.askedEarlier = nil
                    if !was.isEmpty { DispatchQueue.main.async { proxy.scrollTo(was, anchor: .top) } }
                }
                .onChange(of: items.last?.id ?? "") { _, _ in
                    if activeHitID == nil { handleIncomingOutput(proxy: proxy) }
                }
                .onChange(of: prompt?.title ?? "") { _, newTitle in
                    if !newTitle.isEmpty && activeHitID == nil { handleIncomingOutput(proxy: proxy) }
                }
                .onChange(of: activeHitID) { _, hitID in
                    guard let hitID else { return }
                    revealToolRunIfNeeded(for: hitID, in: items)
                    let targetID = scrollTargetID(for: hitID, in: items)
                    DispatchQueue.main.async {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            proxy.scrollTo(targetID, anchor: .center)
                        }
                    }
                }
                .onChange(of: uiState.compose.focused) { _, focused in
                    if focused && uiState.isNearBottom {
                        scrollToBottom(proxy: proxy, animated: !reduceMotion)
                    }
                }

                if uiState.hasSettledInitialScroll && !uiState.isNearBottom {
                    jumpToLatestButton(hasUnread: uiState.hasUnreadBelow) {
                        uiState.hasUnreadBelow = false
                        uiState.isNearBottom = true
                        scrollToBottom(proxy: proxy, animated: !reduceMotion)
                    }
                    .padding(.bottom, 10)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: uiState.isNearBottom)
            .safeAreaInset(edge: .top, spacing: 0) {
                if showFind {
                    SessionFindBar(
                        query: $findQuery,
                        matchCount: hits.count,
                        activeIndex: safeHitIndex,
                        palette: palette,
                        onStep: { delta in
                            guard !hits.isEmpty else { return }
                            findHitIndex = (safeHitIndex + delta + hits.count) % hits.count
                        },
                        onClose: {
                            showFind = false
                            findQuery = ""
                        }
                    )
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ComposerBar(
                    tab: tab,
                    chat: true,
                    model: model,
                    compose: uiState.compose,
                    palette: palette
                ) { text in
                    recordSent(text, tab: tab, msgs: msgs)
                    uiState.isNearBottom = true
                    uiState.hasUnreadBelow = false
                    DispatchQueue.main.async {
                        scrollToBottom(proxy: proxy, animated: !reduceMotion)
                    }
                }
            }
        }
    }

    private func itemMatches(_ item: ChatTimelineItem, hitID: String?) -> Bool {
        guard let hitID else { return false }
        switch item {
        case .message(let m): return m.id == hitID
        case .toolRun(_, let steps): return steps.contains { $0.id == hitID }
        }
    }

    private func revealToolRunIfNeeded(for hitID: String, in items: [ChatTimelineItem]) {
        for item in items {
            if case .toolRun(let runID, let steps) = item, steps.contains(where: { $0.id == hitID }) {
                uiState.expandedTools.insert(runID)
                uiState.expandedTools.insert(hitID)
            }
        }
    }

    private func scrollTargetID(for hitID: String, in items: [ChatTimelineItem]) -> String {
        for item in items {
            if case .toolRun(_, let steps) = item, steps.contains(where: { $0.id == hitID }) {
                return item.id
            }
        }
        return hitID
    }

    @ViewBuilder
    private func timelineItemView(_ item: ChatTimelineItem, tab: MirroredTab, activeAskId: String?) -> some View {
        switch item {
        case .toolRun(let runID, let steps):
            ToolRunView(runID: runID, steps: steps, expanded: $uiState.expandedTools, palette: palette)

        case .message(let msg):
            switch msg.kind {
            case .user:
                UserMessageBubble(message: msg, palette: palette)
            case .assistant:
                if let questions = msg.ask, !questions.isEmpty {
                    AskQuestionCard(
                        message: msg,
                        questions: questions,
                        isLive: msg.id == activeAskId,
                        palette: palette,
                        step: Binding(
                            get: { uiState.askStep[msg.id] ?? 0 },
                            set: { uiState.askStep[msg.id] = $0 }
                        ),
                        picked: Binding(
                            get: { uiState.askPicked[msg.id] ?? [:] },
                            set: { uiState.askPicked[msg.id] = $0 }
                        ),
                        sendKeys: { seqs in sendKeySequence(seqs, to: tab) }
                    )
                } else {
                    AssistantMessageView(text: msg.text, palette: palette)
                }
            case .tool:
                ToolStepRow(step: msg, expanded: $uiState.expandedTools, palette: palette)
            }
        }
    }

    private func jumpToLatestButton(hasUnread: Bool, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 12, weight: .bold))
                Text(hasUnread ? "New Output" : "Jump to Latest")
                    .font(ui(13, bold: true, relativeTo: .footnote))
            }
            .foregroundStyle(hasUnread ? palette.canvas : palette.inkStrong)
            .padding(.horizontal, 14)
            .frame(minHeight: 38)
            .background(
                Capsule()
                    .fill(hasUnread ? palette.accent : palette.surfaceRaised)
            )
            .overlay(
                Capsule()
                    .stroke(palette.hairline, lineWidth: hasUnread ? 0 : 1)
            )
            .shadow(color: Color.black.opacity(palette.isDark ? 0.35 : 0.12), radius: 10, y: 4)
        }
        .buttonStyle(KnifePressButtonStyle())
        .accessibilityLabel(hasUnread ? "Jump to new output at bottom" : "Jump to latest")
    }

    private var inlineConnectionStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: store.offline ? "wifi.slash" : "clock.arrow.circlepath")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.attention)
            Text(connectionMessage)
                .font(ui(13, relativeTo: .footnote))
                .foregroundStyle(palette.ink)
            Spacer(minLength: 4)
            Button("Retry") {
                Task { await store.refresh() }
            }
            .font(ui(13, bold: true, relativeTo: .footnote))
            .foregroundStyle(palette.accent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.attentionFill)
        )
    }

    private var connectionMessage: String {
        if store.offline && store.pendingInputCount > 0 {
            let n = store.pendingInputCount
            return "Offline — \(n) \(n == 1 ? "message" : "messages") queued"
        }
        if store.offline { return "Offline — showing cached session" }
        let n = store.pendingInputCount
        return "Sending \(n) queued \(n == 1 ? "message" : "messages")…"
    }

    private func restoreChatAnchor(proxy: ScrollViewProxy) {
        if uiState.hasSettledInitialScroll && !uiState.isNearBottom, let anchor = uiState.scrollAnchorID {
            proxy.scrollTo(anchor, anchor: .center)
        } else {
            uiState.isNearBottom = true
            uiState.hasUnreadBelow = false
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                proxy.scrollTo("chat-bottom", anchor: .bottom)
                try? await Task.sleep(for: .milliseconds(160))
                uiState.hasSettledInitialScroll = true
            }
        }
    }

    private func handleIncomingOutput(proxy: ScrollViewProxy) {
        if uiState.isNearBottom {
            DispatchQueue.main.async {
                scrollToBottom(proxy: proxy, animated: !reduceMotion)
            }
        } else {
            uiState.hasUnreadBelow = true
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("chat-bottom", anchor: .bottom)
        }
    }

    private func promptKey(_ p: ScreenPrompt) -> String {
        (p.title ?? "") + "|" + p.options.joined(separator: "|")
    }

    private func stopAgent(_ tab: MirroredTab) {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        store.send("\u{1b}", to: tab)
    }

    private func sendKeySequence(_ seqs: [String], to tab: MirroredTab) {
        for (i, key) in seqs.enumerated() {
            if i == 0 {
                store.send(key, to: tab)
            } else {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150 * i))
                    store.send(key, to: tab)
                }
            }
        }
    }

    // ─── Upgraded Terminal Mirror View (Readable Reflow + Fit Width + Prompt Card + Find) ───

    private func terminalView(_ tab: MirroredTab, _ msgs: [ChatMessage]) -> some View {
        let pending = pendingEchoes(tab, msgs, terminal: true)
        let prompt = screenPrompt(tab)
        let decodedScreen = StyledScreen.decode(tab.styled)
        let isAltScreen = decodedScreen?.altScreen == true
        let model = msgs.last { $0.model != nil }?.model
        let safeTermHit = terminalMatchCount > 0 ? ((findHitIndex % terminalMatchCount) + terminalMatchCount) % terminalMatchCount : 0
        let keysHidden = terminalKeys == .onTap && !terminalKeysOpen
        let jobPicks = tab.title.hasPrefix("job:") && tab.attention
        let multiSelect = prompt?.multiSelect == true
        let showJumpButton = !terminalNearBottom || (isAltScreen && remotePagedUp)

        return ZStack(alignment: .bottom) {
            MirrorTextView(
                styled: tab.styled,
                macCols: tab.cols,
                dark: scheme == .dark,
                size: CGFloat(mirrorSize),
                mode: mirrorLayout,
                searchQuery: showFind ? findQuery : "",
                activeHitIndex: safeTermHit,
                scrollToBottomToken: terminalScrollToken,
                pendingPageDirection: remotePaging,
                lineRatio: $uiState.terminalLineRatio,
                isNearBottom: $terminalNearBottom,
                matchCount: $terminalMatchCount,
                onRemotePage: { dir in
                    triggerRemotePage(dir, tab: tab, isAltScreen: isAltScreen)
                },
                onPullHint: { hint in
                    remotePullHint = hint
                }
            ) { newSize in
                pinchBadgeSize = Int(round(newSize))
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(900))
                    if pinchBadgeSize == Int(round(newSize)) { pinchBadgeSize = nil }
                }
            }

            if showJumpButton {
                jumpToLatestButton(hasUnread: false) {
                    if isAltScreen && remotePagedUp {
                        remotePagedUp = false
                        remotePaging = .down
                        store.send("\u{1b}[1;5F", to: tab)
                    }
                    terminalScrollToken += 1
                    terminalNearBottom = true
                }
                .padding(.bottom, 10)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
            }

            if let banner = remoteScrollBanner {
                HStack(spacing: 6) {
                    if remotePaging != nil {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: banner.symbol)
                            .font(.system(size: 11, weight: .bold))
                    }
                    Text(banner.text)
                        .font(ui(12, bold: true, relativeTo: .caption))
                }
                .foregroundStyle(banner.ready ? palette.canvas : palette.inkStrong)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(banner.ready ? palette.accent : palette.surfaceRaised))
                .overlay(Capsule().stroke(palette.hairline, lineWidth: banner.ready ? 0 : 1))
                .frame(maxHeight: .infinity, alignment: banner.top ? .top : .bottom)
                .padding(banner.top ? .top : .bottom, banner.top ? 12 : (showJumpButton ? 58 : 12))
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if let pt = pinchBadgeSize {
                Text("\(pt) pt")
                    .font(mono(13, bold: true, relativeTo: .footnote))
                    .monospacedDigit()
                    .foregroundStyle(palette.inkStrong)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(palette.surfaceRaised))
                    .overlay(Capsule().stroke(palette.hairline, lineWidth: 1))
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 12)
                    .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showJumpButton)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: remotePullHint)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: remotePaging)
        .onChange(of: tab.styled) { _, _ in
            remotePaging = nil
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if showFind {
                SessionFindBar(
                    query: $findQuery,
                    matchCount: terminalMatchCount,
                    activeIndex: safeTermHit,
                    palette: palette,
                    onStep: { delta in
                        guard terminalMatchCount > 0 else { return }
                        findHitIndex = (safeTermHit + delta + terminalMatchCount) % terminalMatchCount
                    },
                    onClose: {
                        showFind = false
                        findQuery = ""
                    }
                )
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                // Interactive tap-to-answer permission prompt right over terminal sessions too
                if let prompt, !hideTerminalPrompt {
                    let key = promptKey(prompt)
                    VStack(spacing: 4) {
                        HStack {
                            Spacer()
                            Button {
                                hideTerminalPrompt = true
                            } label: {
                                Label("Show Raw Screen", systemImage: "chevron.down")
                                    .font(ui(12, bold: true, relativeTo: .caption))
                                    .foregroundStyle(palette.inkSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                        }
                        PermissionPromptCard(
                            prompt: prompt,
                            answered: uiState.isPromptAnswered(key, stamp: tab.updatedAt),
                            palette: palette,
                            onPick: { idx in
                                uiState.markPromptAnswered(key, stamp: tab.updatedAt)
                                store.send("\(idx + 1)", to: tab)
                            },
                            onMultiSubmit: {
                                uiState.markPromptAnswered(key, stamp: tab.updatedAt)
                                store.send(ScreenPrompt.multiSelectSubmit, to: tab)
                            }
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .background(.bar)
                }

                ForEach(pending) { echo in
                    HStack(spacing: 8) {
                        Text(echo.text).lineLimit(1)
                        Spacer(minLength: 0)
                        Text("Sending…")
                    }
                    .font(mono(12, relativeTo: .caption))
                    .foregroundStyle(palette.inkSecondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.bar)
                }

                if !keysHidden || jobPicks || multiSelect {
                    TerminalKeyStrip(
                        tab: tab,
                        showJobPicks: jobPicks,
                        multiSelect: multiSelect,
                        answersOnly: keysHidden,
                        altScreen: isAltScreen,
                        remotePagedUp: remotePagedUp,
                        palette: palette
                    ) { seq in
                        if seq == "\u{1b}[5~" {
                            triggerRemotePage(.up, tab: tab, isAltScreen: isAltScreen)
                        } else if seq == "\u{1b}[6~" {
                            triggerRemotePage(.down, tab: tab, isAltScreen: isAltScreen)
                        } else if seq == "\u{1b}[1;5F" {
                            remotePagedUp = false
                            remotePaging = .down
                            store.send(seq, to: tab)
                            terminalScrollToken += 1
                        } else {
                            store.send(seq, to: tab)
                        }
                    }
                }

                ComposerBar(
                    tab: tab,
                    chat: false,
                    model: model,
                    keysOpen: terminalKeys == .onTap ? $terminalKeysOpen : nil,
                    compose: uiState.compose,
                    palette: palette
                ) { text in
                    recordSent(text, tab: tab, msgs: msgs)
                }
            }
        }
        .onChange(of: prompt?.title ?? "") { _, _ in
            hideTerminalPrompt = false
        }
    }

    private var remoteScrollBanner: (text: String, symbol: String, ready: Bool, top: Bool)? {
        if let dir = remotePaging {
            return (
                dir == .up ? "Scrolling up on Mac…" : "Scrolling down on Mac…",
                dir == .up ? "arrow.up" : "arrow.down",
                false,
                dir == .up
            )
        }
        switch remotePullHint {
        case .up(let ready):
            return (ready ? "Release to Scroll Up" : "Pull to Scroll Up", "arrow.up", ready, true)
        case .down(let ready):
            return (ready ? "Release to Scroll Down" : "Pull to Scroll Down", "arrow.down", ready, false)
        case nil:
            return nil
        }
    }

    private func triggerRemotePage(_ dir: RemotePageDirection, tab: MirroredTab, isAltScreen: Bool) {
        let seq = dir == .up ? "\u{1b}[5~" : "\u{1b}[6~"
        remotePaging = dir
        if isAltScreen && dir == .up { remotePagedUp = true }
        let tabId = tab.id
        let stamp = tab.styled
        store.send(seq, to: tab)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            if remotePaging == dir && store.tabs.first(where: { $0.id == tabId })?.styled == stamp {
                remotePaging = nil
            }
        }
    }

    private func recordSent(_ text: String, tab: MirroredTab, msgs: [ChatMessage]) {
        uiState.echoes.removeAll { $0.sent.timeIntervalSinceNow < -30 }
        if !text.isEmpty {
            uiState.echoes.append(SentEcho(text: text, after: msgs.last?.id, stamp: tab.updatedAt))
        }
    }
}

// ─── Scroll Tracking Helpers (iOS 18+ precise geometry, iOS 17 safe fallback) ───

private extension View {
    @ViewBuilder
    func trackBottomAnchor(uiState: SessionUIState) -> some View {
        if #available(iOS 18.0, *) {
            onScrollGeometryChange(for: Bool.self) { geo in
                if geo.contentSize.height <= geo.visibleRect.height + 24 {
                    return true
                }
                return geo.visibleRect.maxY >= geo.contentSize.height - 80
            } action: { _, nearBottom in
                guard uiState.hasSettledInitialScroll else { return }
                if uiState.isNearBottom != nearBottom {
                    uiState.isNearBottom = nearBottom
                    if nearBottom { uiState.hasUnreadBelow = false }
                }
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func trackVisibleAnchor(id: String, uiState: SessionUIState) -> some View {
        if #available(iOS 18.0, *) {
            onScrollVisibilityChange(threshold: 0.4) { visible in
                if visible && uiState.hasSettledInitialScroll && !uiState.isNearBottom {
                    uiState.scrollAnchorID = id
                }
            }
        } else {
            self
        }
    }
}

// ─── Usage Limits Sheet ───

private struct UsageLimitsSheet: View {
    let bars: [UsageBar]
    let palette: KnifePalette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if bars.isEmpty {
                    ContentUnavailableView {
                        Label("No Usage Data", systemImage: "gauge.with.needle")
                            .font(ui(18, bold: true, relativeTo: .headline))
                            .foregroundStyle(palette.inkStrong)
                    } description: {
                        Text("Usage limits appear here when your Mac session's status line displays active quota bars.")
                            .font(ui(14, relativeTo: .subheadline))
                            .foregroundStyle(palette.inkSecondary)
                    }
                } else {
                    ScrollView {
                        VStack(spacing: 16) {
                            ForEach(bars) { bar in
                                usageRow(bar)
                            }
                        }
                        .padding(18)
                    }
                }
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("Usage Limits")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .font(ui(16, bold: true, relativeTo: .body))
                }
            }
        }
        .presentationDetents([.height(CGFloat(190 + max(1, bars.count) * 90)), .medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func usageRow(_ bar: UsageBar) -> some View {
        let high = bar.pct >= 85
        let barColor = high ? palette.attention : palette.accent
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if high {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.attention)
                        .accessibilityHidden(true)
                }
                Text(bar.title.capitalized)
                    .font(ui(14, bold: true, relativeTo: .subheadline))
                    .foregroundStyle(palette.inkStrong)
                Spacer(minLength: 8)
                if let reset = bar.reset {
                    Text("Resets in \(reset)")
                        .font(ui(12, relativeTo: .caption))
                        .monospacedDigit()
                        .foregroundStyle(palette.inkSecondary)
                }
            }

            HStack(spacing: 10) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.surfaceRaised)
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(8, g.size.width * CGFloat(bar.pct) / 100))
                    }
                }
                .frame(height: 10)

                Text("\(bar.pct)%")
                    .font(ui(14, bold: true, relativeTo: .subheadline))
                    .monospacedDigit()
                    .foregroundStyle(high ? palette.attention : palette.inkStrong)
                    .frame(minWidth: 42, alignment: .trailing)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(high ? palette.attention.opacity(0.45) : palette.hairline, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(usageAccessibility(bar))
    }

    private func usageAccessibility(_ bar: UsageBar) -> String {
        var text = "\(bar.title), \(bar.pct) percent used"
        if bar.pct >= 85 { text += ", nearing limit" }
        if let reset = bar.reset { text += ", resets in \(reset)" }
        return text
    }
}

// ─── Composer Bar (Chat & Terminal, Visible Dictation, Autocorrect On, 44 pt Targets) ───

private struct ComposerBar: View {
    let tab: MirroredTab
    let chat: Bool
    var model: String? = nil
    /// Whether the terminal keys are shown; nil when there's no button for them.
    var keysOpen: Binding<Bool>? = nil
    @Bindable var compose: Compose
    let palette: KnifePalette
    let onSent: (String) -> Void

    @EnvironmentObject var store: MirrorStore
    @State private var photos: [PhotosPickerItem] = []
    @State private var showLibrary = false
    @State private var showCamera = false
    @State private var dictating = false
    @State private var dictationBase = ""
    @State private var dictationLast = ""

    private var canSend: Bool {
        !compose.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !compose.attached.isEmpty
    }
    private var stopping: Bool { !canSend && tab.working && !tab.attention }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(palette.hairline).frame(height: 0.5)
            VStack(spacing: 0) {
                attachmentStrip
                modelRow
                inputRow
            }
            .frame(maxWidth: KnifeMetrics.readableMaxWidth + 24)
            .frame(maxWidth: .infinity)
        }
        .background(.bar)
        .onDisappear {
            if dictating { stopDictation() }
        }
    }

    /// The model, and the button for the terminal keys when they're only shown on tap.
    @ViewBuilder
    private var modelRow: some View {
        if model?.isEmpty == false || keysOpen != nil {
            HStack(spacing: 8) {
                modelPill
                if let keysOpen { keysButton(keysOpen) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    private func keysButton(_ open: Binding<Bool>) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            open.wrappedValue.toggle()
        } label: {
            Text(verbatim: "0") // as tall as the model beside it, at any text size
                .font(mono(12, relativeTo: .caption))
                .hidden()
                .overlay {
                    Image(systemName: "keyboard")
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize()
                }
                .foregroundStyle(open.wrappedValue ? palette.accent : palette.inkSecondary)
                .padding(.horizontal, 18)
                .padding(.vertical, 5)
                .background(Capsule().fill(open.wrappedValue ? palette.accentFill : palette.surface))
                .overlay(Capsule().stroke(open.wrappedValue ? palette.accent.opacity(0.4) : palette.hairline, lineWidth: 1))
                .padding(8) // a finger's worth of target around it, taken back below
                .contentShape(Rectangle())
        }
        .buttonStyle(KnifePressButtonStyle())
        .padding(-8)
        .accessibilityLabel(open.wrappedValue ? "Hide terminal keys" : "Show terminal keys")
        .accessibilityHint("Escape, Tab, Control C, arrows, Return, and page keys")
    }

    @ViewBuilder
    private var modelPill: some View {
        let parts = (model ?? "").components(separatedBy: " · ")
        if let model, ChatTranscript.models.contains(where: parts[0].contains) {
            Menu {
                Section("Model") {
                    ForEach(ChatTranscript.models, id: \.self) { name in
                        modelPickButton(name, selected: parts[0].contains(name), command: "/model ")
                    }
                }
                Section("Reasoning Effort") {
                    ForEach(ChatTranscript.efforts, id: \.self) { level in
                        modelPickButton(level, selected: parts.count > 1 && parts[1] == level, command: "/effort ")
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(model)
                        .font(mono(12, relativeTo: .caption))
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(palette.inkSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(palette.surface))
                .overlay(Capsule().stroke(palette.hairline, lineWidth: 1))
            }
            .menuOrder(.fixed)
            .accessibilityLabel("Model and effort: \(model)")
            .accessibilityHint("Opens menu to switch model or reasoning effort")
        } else if let model, !model.isEmpty {
            Text(model)
                .font(mono(12, relativeTo: .caption))
                .foregroundStyle(palette.inkTertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(palette.surface))
                .overlay(Capsule().stroke(palette.hairline, lineWidth: 1))
        }
    }

    private func modelPickButton(_ name: String, selected: Bool, command: String) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            store.send(command + name + "\r", to: tab)
        } label: {
            if selected { Label(name, systemImage: "checkmark") } else { Text(name) }
        }
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 6) {
            photoButton

            HStack(alignment: .bottom, spacing: 4) {
                ComposeField(
                    text: $compose.draft,
                    focused: $compose.focused,
                    placeholder: dictating ? "Listening…" : (chat ? "Message" : "Type message or command"),
                    maxLines: chat ? 5 : 4,
                    inset: UIEdgeInsets(top: 9, left: 12, bottom: 9, right: 4),
                    prose: chat,
                    onImage: attach,
                    onReturn: submit
                )

                Button {
                    toggleDictation()
                } label: {
                    Image(systemName: dictating ? "waveform.circle.fill" : "mic")
                        .font(.system(size: dictating ? 22 : 17, weight: .medium))
                        .foregroundStyle(dictating ? palette.danger : palette.inkSecondary)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(KnifePressButtonStyle())
                .accessibilityLabel(dictating ? "Stop dictation" : "Dictate message")
                .accessibilityHint("Converts speech to text in the message box")
            }
            .background(
                RoundedRectangle(cornerRadius: KnifeMetrics.composerRadius, style: .continuous)
                    .fill(dictating ? palette.dangerFill.opacity(0.6) : palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: KnifeMetrics.composerRadius, style: .continuous)
                    .stroke(dictating ? palette.danger.opacity(0.6) : palette.hairline, lineWidth: 1)
                    .allowsHitTesting(false)
            )

            if !chat && compose.focused {
                Button {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(palette.inkSecondary)
                        .frame(width: KnifeMetrics.minTouchTarget, height: KnifeMetrics.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(KnifePressButtonStyle())
                .accessibilityLabel("Dismiss keyboard")
            }

            Button(action: stopping ? stop : submit) {
                Image(systemName: stopping ? "stop.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(
                        stopping ? palette.danger : (canSend ? palette.accent : palette.inkTertiary.opacity(0.45))
                    )
                    .frame(width: KnifeMetrics.minTouchTarget, height: KnifeMetrics.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(KnifePressButtonStyle())
            .disabled(!canSend && !stopping)
            .accessibilityLabel(stopping ? "Stop agent" : "Send message")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    private var photoButton: some View {
        Menu {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { showCamera = true } label: { Label("Take Photo", systemImage: "camera") }
            }
            Button { showLibrary = true } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(palette.inkSecondary)
                .frame(width: KnifeMetrics.minTouchTarget, height: KnifeMetrics.minTouchTarget)
                .background(Circle().fill(palette.surface))
                .overlay(Circle().stroke(palette.hairline, lineWidth: 1))
                .contentShape(Circle())
        }
        .accessibilityLabel("Attach photo")
        .photosPicker(isPresented: $showLibrary, selection: $photos, matching: .images)
        .fullScreenCover(isPresented: $showCamera) { CameraPicker(shot: attach).ignoresSafeArea() }
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task {
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) { attach(data) }
                }
            }
        }
    }

    private func toggleDictation() {
        if dictating {
            stopDictation()
            return
        }
        let existing = compose.draft
        dictationBase = existing.isEmpty || existing.hasSuffix(" ") ? existing : existing + " "
        dictationLast = existing
        let started = Dictation.shared.start { heard in
            guard compose.draft == dictationLast else { return }
            dictationLast = dictationBase + heard
            compose.draft = dictationLast
        }
        if started {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            dictating = true
        }
    }

    private func stopDictation() {
        Dictation.shared.stop()
        dictating = false
    }

    private func attach(_ img: UIImage) {
        if let data = img.jpegData(compressionQuality: 0.9) { attach(data) }
    }

    private func attach(_ data: Data) {
        guard let b64 = jpegBase64(data),
              let jpg = Data(base64Encoded: b64),
              let img = UIImage(data: jpg) else { return }
        compose.attached.append((UUID(), img.preparingThumbnail(of: CGSize(width: 160, height: 160)) ?? img, b64))
    }

    private func jpegBase64(_ data: Data) -> String? {
        guard let img = UIImage(data: data) else { return nil }
        for side in [2048.0, 1536, 1024, 768] {
            let scale = min(1, side / max(img.size.width, img.size.height))
            let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
            let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
            let small = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
            if let jpg = small.jpegData(compressionQuality: 0.7), jpg.count < 650_000 {
                return jpg.base64EncodedString()
            }
        }
        return nil
    }

    private func stop() {
        if dictating { stopDictation() }
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        store.send("\u{1b}", to: tab)
    }

    @ViewBuilder
    private var attachmentStrip: some View {
        if !compose.attached.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(compose.attached, id: \.id) { a in
                        Image(uiImage: a.thumb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 60, height: 60)
                            .clipShape(RoundedRectangle(cornerRadius: KnifeMetrics.thumbRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: KnifeMetrics.thumbRadius, style: .continuous)
                                    .stroke(palette.hairline, lineWidth: 1)
                            )
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    compose.attached.removeAll { $0.id == a.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 18))
                                        .foregroundStyle(.white, .black.opacity(0.72))
                                        .frame(width: 28, height: 28)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove attached photo")
                            }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func submit() {
        if dictating { stopDictation() }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        for a in compose.attached { store.send(CloudSync.imagePrefix + a.b64, to: tab) }
        let sep = !compose.attached.isEmpty && !compose.draft.isEmpty && !tab.chat.isEmpty ? "\n" : ""
        compose.attached = []
        let payload = compose.draft
        store.send(sep + payload + "\r", to: tab)
        onSent(payload.trimmingCharacters(in: .whitespacesAndNewlines))
        compose.draft = ""
    }
}

// ─── ComposeField (UITextView with Dynamic Type, Autocorrect, Paste Image & Hold-to-Talk) ───

struct ComposeField: UIViewRepresentable {
    @Binding var text: String
    var focused: Binding<Bool> = .constant(false)
    let placeholder: String
    var maxLines = 5
    var inset = UIEdgeInsets.zero // padding inside the text view, so taps on it still open the keyboard (Duo fix)
    var prose = false
    var onImage: ((UIImage) -> Void)? = nil
    let onReturn: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let tv = PasteTextView()
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.adjustsFontForContentSizeCategory = true
        tv.font = uiKitFont(prose ? 16 : 14, bold: false, mono: !prose, textStyle: prose ? .body : .callout)
        tv.textColor = .label
        tv.textContainerInset = inset
        tv.textContainer.lineFragmentPadding = 0
        tv.returnKeyType = .send
        applyInputTraits(to: tv)
        let hint = context.coordinator.hint
        hint.text = placeholder
        hint.font = tv.font
        hint.adjustsFontForContentSizeCategory = true
        hint.textColor = .placeholderText
        hint.sizeToFit()
        hint.frame.origin = CGPoint(x: inset.left, y: inset.top)
        tv.addSubview(hint)
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.5
        hold.delegate = context.coordinator
        tv.addGestureRecognizer(hold)
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        context.coordinator.parent = self
        (tv as? PasteTextView)?.onImage = onImage
        applyInputTraits(to: tv)
        let targetFont = uiKitFont(prose ? 16 : 14, bold: false, mono: !prose, textStyle: prose ? .body : .callout)
        if tv.font != targetFont {
            tv.font = targetFont
            context.coordinator.hint.font = targetFont
        }
        if context.coordinator.hint.text != placeholder && !context.coordinator.holdingDictation {
            context.coordinator.hint.text = placeholder
            context.coordinator.hint.sizeToFit()
        }
        guard tv.text != text else { return }
        tv.text = text
        context.coordinator.hint.isHidden = !text.isEmpty
        tv.invalidateIntrinsicContentSize()
    }

    private func applyInputTraits(to tv: UITextView) {
        if tv.autocorrectionType != .yes { tv.autocorrectionType = .yes }
        if tv.spellCheckingType != .yes { tv.spellCheckingType = .yes }
        if tv.autocapitalizationType != .sentences { tv.autocapitalizationType = .sentences }
        let smartQuotes: UITextSmartQuotesType = prose ? .default : .no
        let smartDashes: UITextSmartDashesType = prose ? .default : .no
        let smartInsert: UITextSmartInsertDeleteType = prose ? .default : .no
        if tv.smartQuotesType != smartQuotes { tv.smartQuotesType = smartQuotes }
        if tv.smartDashesType != smartDashes { tv.smartDashesType = smartDashes }
        if tv.smartInsertDeleteType != smartInsert { tv.smartInsertDeleteType = smartInsert }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView tv: UITextView, context: Context) -> CGSize? {
        guard let w = proposal.width, w > 0, w.isFinite else { return nil }
        let line = tv.font?.lineHeight ?? 20
        let h = tv.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height
        let pad = inset.top + inset.bottom
        return CGSize(width: w, height: min(max(h, line + pad), ceil(line * CGFloat(maxLines)) + pad))
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: ComposeField
        let hint = UILabel()
        var holdingDictation = false
        init(_ parent: ComposeField) { self.parent = parent }

        @objc func hold(_ g: UILongPressGestureRecognizer) {
            guard let tv = g.view as? UITextView else { return }
            switch g.state {
            case .began:
                let base = tv.text.isEmpty || tv.text.hasSuffix(" ") ? tv.text ?? "" : tv.text + " "
                var last = tv.text ?? ""
                let on = Dictation.shared.start { [weak self, weak tv] heard in
                    guard let self, let tv, tv.text == last else { return }
                    last = base + heard
                    tv.text = last
                    self.textViewDidChange(tv)
                }
                guard on else { tv.becomeFirstResponder(); return } // no mic (or asking for it): a hold is a tap
                holdingDictation = true
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                hint.text = "Listening…"; hint.sizeToFit()
                tv.backgroundColor = UIColor(knifeAccent).withAlphaComponent(0.16)
            case .ended, .cancelled, .failed:
                holdingDictation = false
                Dictation.shared.stop()
                hint.text = parent.placeholder; hint.sizeToFit()
                tv.backgroundColor = .clear
            default: break
            }
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { g.view?.isFirstResponder == false }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other.view == g.view
        }

        func textView(_ tv: UITextView, shouldChangeTextIn range: NSRange, replacementText s: String) -> Bool {
            guard s == "\n", tv.markedTextRange == nil else { return true }
            parent.onReturn()
            return false
        }

        func textViewDidChange(_ tv: UITextView) {
            parent.text = tv.text
            hint.isHidden = !tv.text.isEmpty
            tv.invalidateIntrinsicContentSize()
        }

        func textViewDidBeginEditing(_ tv: UITextView) { parent.focused.wrappedValue = true }
        func textViewDidEndEditing(_ tv: UITextView) { parent.focused.wrappedValue = false }
    }
}

private final class PasteTextView: UITextView {
    var onImage: ((UIImage) -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onImage != nil, UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if let onImage, UIPasteboard.general.hasImages, let img = UIPasteboard.general.image { onImage(img) }
        else { super.paste(sender) }
    }
}

private struct CameraPicker: UIViewControllerRepresentable {
    let shot: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage { parent.shot(img) }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

// ─── Voice Dictation ───

final class Dictation {
    static let shared = Dictation()
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func start(_ heard: @escaping (String) -> Void) -> Bool {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              AVAudioApplication.shared.recordPermission == .granted else {
            SFSpeechRecognizer.requestAuthorization { _ in AVAudioApplication.requestRecordPermission { _ in } }
            return false
        }
        guard request == nil, let rec = SFSpeechRecognizer(), rec.isAvailable else { return false }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.addsPunctuation = true
        req.requiresOnDeviceRecognition = rec.supportsOnDeviceRecognition
        let input = engine.inputNode
        do {
            try AVAudioSession.sharedInstance().setCategory(.record, mode: .measurement, options: .duckOthers)
            try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buf, _ in req.append(buf) }
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            return false
        }
        request = req
        rec.recognitionTask(with: req) { result, _ in
            guard let text = result?.bestTranscription.formattedString, !text.isEmpty else { return }
            DispatchQueue.main.async { heard(text) }
        }
        return true
    }

    func stop() {
        guard let req = request else { return }
        request = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        req.endAudio()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
