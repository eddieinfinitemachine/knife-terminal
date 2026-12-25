import SwiftUI
import AppKit
import UniformTypeIdentifiers
import KnifeKit

/// Native SwiftUI workspace for multi-agent tabs (`knife-debate.sh`).
/// Tails `$KNIFE_DEBATE_DIR/events.jsonl` incrementally and renders live per-agent progress,
/// side-by-side or tabbed Markdown cards, collapsible tool ledgers, git diffs, clickable
/// post-debate actions (Apply / Apply & Review / Steer / Keep Plan), and an atomic Skip button
/// for slow or hung models. Toggle to raw PTY terminal anytime via the header or `⌘⌥C`.
struct MultiAgentPane: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var tab: TabModel
    var previewSession: MultiAgentSession? = nil
    @ObservedObject private var theme = AppModel.shared.theme
    @ObservedObject private var catalog = TeamModelCatalog.shared

    @State private var session = MultiAgentSession()
    @State private var reader = MultiAgentLogReader()
    @State private var cwd: String?
    @State private var selectedAgentByPhase: [String: String] = [:]
    @State private var layoutByPhase: [String: Bool] = [:] // true = side-by-side, false = tabs
    @State private var expandedTools: Set<String> = []
    @State private var expandedDiffs: Set<String> = []
    @State private var skippingAgents: Set<String> = []
    @State private var stoppingTurn = false
    @State private var sendingAction = false
    @State private var steeringTurnId: Int? = nil
    @State private var steerDraft = ""
    @State private var draft = ""
    @State private var dropped = ""
    @State private var copiedId: String? = nil
    @State private var pinnedToBottom = true
    @State private var pendingPrompt: String? = nil
    @State private var containerWidth: CGFloat = 900

    private final class MarkdownCache {
        var blocks: [String: [ChatBlock]] = [:]
        var inlines: [String: AttributedString] = [:]
    }
    @State private var mdCache = MarkdownCache()

    private var paper: Color { Color(nsColor: theme.nsColor(theme.current.background)) }
    private var accent: Color { theme.accentColor }
    private func ansi(_ i: Int) -> Color { Color(nsColor: theme.nsColor(theme.current.ansi[i])) }
    private func bodyFont(_ size: CGFloat, bold: Bool = false) -> Font { ui(size * theme.textScale, bold: bold) }
    private func codeFont(_ size: CGFloat) -> Font { Font.custom("Space Mono", size: size * theme.textScale) }
    private func primaryOrMuted(_ active: Bool) -> AnyShapeStyle { active ? AnyShapeStyle(Color.primary) : theme.muted }
    private func paperOrMuted(_ active: Bool) -> AnyShapeStyle { active ? AnyShapeStyle(paper) : theme.muted }

    private var displayedSession: MultiAgentSession {
        previewSession ?? session
    }
    private var activeAgents: [String] {
        displayedSession.agents.isEmpty ? tab.agents.map(\.rawValue) : displayedSession.agents
    }
    private var activeLead: String {
        displayedSession.lead.isEmpty ? (activeAgents.first ?? "") : displayedSession.lead
    }
    private var activeMode: TeamMode {
        TeamMode(rawValue: displayedSession.mode) ?? tab.mode
    }
    private var debateDir: String? {
        if !displayedSession.dir.isEmpty { return displayedSession.dir }
        return tab.debateDir
    }
    private var promptHistory: [String] {
        displayedSession.turns.map(\.prompt).filter { !$0.isEmpty }
    }
    private func modelFor(_ agent: String, in cur: MultiAgentSession) -> String? {
        catalog.displayLabel(for: agent, dir: debateDir, sessionModel: cur.models[agent])
    }
    private func modelFor(_ run: MultiAgentTurn.AgentRun, in cur: MultiAgentSession) -> String? {
        if let m = run.model, !m.isEmpty { return m }
        return modelFor(run.agent, in: cur)
    }

    var body: some View {
        let cur = displayedSession
        VStack(spacing: 0) {
            headerBar(cur)
            Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottomTrailing) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 24) {
                                if cur.turns.isEmpty && pendingPrompt == nil {
                                    emptyState
                                } else {
                                    ForEach(cur.turns) { turn in
                                        turnSection(turn, session: cur, width: geo.size.width)
                                            .id("turn-\(turn.id)")
                                    }
                                    if let p = pendingPrompt {
                                        optimisticPromptRow(p)
                                    }
                                }
                                if !cur.notices.isEmpty {
                                    ForEach(cur.notices.suffix(2)) { n in
                                        noticeRow(n)
                                    }
                                }
                                Color.clear.frame(height: 1)
                                    .id("bottom-anchor")
                                    .onAppear { pinnedToBottom = true }
                                    .onDisappear { pinnedToBottom = false }
                            }
                            .frame(maxWidth: min(geo.size.width, 1080), alignment: .leading)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 20)
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .onChange(of: cur.turns.count) {
                            if pinnedToBottom { scrollBottom(proxy) }
                        }
                        .onChange(of: cur.turns.last?.phases.count) {
                            if pinnedToBottom { scrollBottom(proxy) }
                        }
                        .onChange(of: cur.turns.last?.consensus?.text) {
                            if pinnedToBottom { scrollBottom(proxy) }
                        }
                        .onChange(of: cur.turns.last?.awaitingAction != nil) {
                            if pinnedToBottom { scrollBottom(proxy) }
                        }

                        if !pinnedToBottom && !cur.turns.isEmpty {
                            Button {
                                pinnedToBottom = true
                                scrollBottom(proxy)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text("Jump to Latest")
                                        .font(ui(11, bold: true))
                                }
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(paper)
                                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.primary.opacity(0.22), lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 16))
                                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                            }
                            .buttonStyle(.plain)
                            .padding(16)
                        }
                    }
                    .onAppear { containerWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, w in containerWidth = w }
                }
            }
            Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)
            composerBar(cur)
        }
        .background(paper)
        .environment(\.openURL, openLinks)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let path = url?.path else { return }
                    DispatchQueue.main.async { dropped += (dropped.isEmpty ? "" : " ") + shellQuote(path) }
                }
            }
            return true
        }
        .onAppear {
            if previewSession == nil {
                controller.chatPanes += 1
                tab.startDeferred()
            }
        }
        .onDisappear {
            if previewSession == nil {
                controller.chatPanes -= 1
            }
        }
        .task(id: "\(tab.id)-\(tab.debateDir ?? "")") {
            guard previewSession == nil else { return }
            reader = MultiAgentLogReader()
            let cdir = Instance.claudeDir
            let detected = await Task.detached(priority: .utility) {
                TeamModelCatalog.detectConfiguredDefaults(claudeDir: cdir)
            }.value
            guard !Task.isCancelled else { return }
            if let dir = tab.debateDir {
                let initialOv = await Task.detached(priority: .utility) {
                    TeamModelCatalog.readOverridesFile(dir: dir)
                }.value
                guard !Task.isCancelled else { return }
                catalog.applyExternalOverrides(initialOv, for: dir)
            }
            session = MultiAgentSession(
                agents: tab.agents.map(\.rawValue),
                mode: tab.mode.rawValue,
                lead: tab.agents.first?.rawValue ?? "",
                dir: tab.debateDir ?? "",
                models: detected
            )
            pendingPrompt = nil
            while !Task.isCancelled {
                cwd = tab.currentCwd ?? tab.opts.cwd
                if let dir = tab.debateDir {
                    let evPath = dir + "/events.jsonl"
                    let prev = reader
                    let updated: MultiAgentLogReader? = await Task.detached(priority: .utility) {
                        var copy = prev
                        return copy.poll(fileAt: evPath) ? copy : nil
                    }.value
                    guard !Task.isCancelled else { return }
                    if let updated {
                        reader = updated
                        var merged = updated.session
                        for (k, v) in detected where merged.models[k] == nil {
                            merged.models[k] = v
                        }
                        session = merged
                        let freshOv = await Task.detached(priority: .utility) {
                            TeamModelCatalog.readOverridesFile(dir: dir)
                        }.value
                        guard !Task.isCancelled else { return }
                        catalog.applyExternalOverrides(freshOv, for: dir)
                        if let p = pendingPrompt, session.turns.last?.prompt == p {
                            pendingPrompt = nil
                        }
                        if !session.isBusy {
                            stoppingTurn = false
                            skippingAgents.removeAll()
                        }
                        if session.pendingActionTurn == nil {
                            sendingAction = false
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    // ─── Top Header Strip ───

    private func headerBar(_ cur: MultiAgentSession) -> some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(activeAgents, id: \.self) { a in
                        let isLead = a == activeLead
                        let model = modelFor(a, in: cur)
                        let hasOverride = catalog.override(for: a, dir: debateDir) != nil
                        HStack(spacing: 5) {
                            Circle()
                                .fill(agentColor(a))
                                .frame(width: 7, height: 7)
                            Text(a)
                                .font(ui(11.5, bold: isLead))
                                .foregroundStyle(primaryOrMuted(isLead))
                            if let ag = Agent(rawValue: a) {
                                Menu {
                                    AgentModelMenuContent(agent: ag, dir: debateDir, sessionModel: cur.models[a])
                                } label: {
                                    HStack(spacing: 3) {
                                        Text(model ?? "default")
                                            .font(codeFont(9.5))
                                            .foregroundStyle(hasOverride ? AnyShapeStyle(Color.primary) : theme.muted)
                                            .lineLimit(1)
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 7.5, weight: .semibold))
                                            .foregroundStyle(theme.faint)
                                    }
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.primary.opacity(hasOverride ? 0.09 : 0.055))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4)
                                            .stroke(Color.primary.opacity(hasOverride ? 0.24 : 0.12), lineWidth: 1)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                }
                                .menuStyle(.button)
                                .menuIndicator(.hidden)
                                .buttonStyle(.plain)
                                .fixedSize()
                                .help("Change \(a)'s model and effort for this tab (applies on next turn)")
                            }
                            if isLead && activeAgents.count > 1 {
                                Text("lead")
                                    .font(ui(9.5, bold: true))
                                    .foregroundStyle(theme.faint)
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.05))
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                        }
                        .fixedSize()
                    }
                }
            }

            Spacer(minLength: 8)

            Menu {
                ForEach(TeamMode.allCases, id: \.self) { m in
                    Button {
                        switchMode(m)
                    } label: {
                        Text((m == activeMode ? "✓ " : "   ") + m.label)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(activeMode.label)
                        .font(ui(11, bold: true))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(theme.faint)
                }
                .padding(.horizontal, 9).frame(height: 24)
                .background(Color.primary.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.16), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(cur.isBusy)
            .help("Switch multi-agent mode")

            Menu {
                if activeAgents.count >= 2 {
                    Button("Swap Lead") { sendLine("/swap") }
                        .disabled(cur.isBusy)
                }
                Button("Retry Skipped Agents") { sendLine("/retry") }
                    .disabled(cur.isBusy)
                Button("Reset Agent Memory") { sendLine("/reset") }
                    .disabled(cur.isBusy)
                if let dir = debateDir {
                    Divider()
                    Button("Reveal Transcripts in Finder") {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir)
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .frame(width: 26, height: 24)
                    .background(Color.primary.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.16), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .help("Team actions")

            Button {
                tab.showRawTerminal = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "terminal")
                        .font(.system(size: 10.5))
                    Text("Terminal")
                        .font(ui(11, bold: true))
                }
                .padding(.horizontal, 9).frame(height: 24)
                .background(Color.primary.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.16), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help("Show raw terminal output  ⌘⌥C")
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
    }

    // ─── Empty State ───

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(activeAgents.map { $0.capitalized }.joined(separator: " + "))
                    .font(bodyFont(18, bold: true))
                Text(modeSummary)
                    .font(bodyFont(13))
                    .foregroundStyle(theme.muted)
            }
            VStack(alignment: .leading, spacing: 8) {
                starterButton(
                    title: "Compare approaches before coding",
                    detail: "Debate mode · independent proposals, cross-critique, merged plan",
                    prompt: "/debate "
                )
                starterButton(
                    title: "Build with \(activeLead), cross-review the diff",
                    detail: "Build + Review · lead edits, peer checks real git diff until LGTM",
                    prompt: "/pair "
                )
                starterButton(
                    title: "Split into parallel waves",
                    detail: "Work Together · disjoint files built in parallel, then reviewed",
                    prompt: "/together "
                )
            }
        }
        .frame(maxWidth: 640, alignment: .leading)
        .padding(.top, 24)
    }

    private var modeSummary: String {
        switch activeMode {
        case .auto:
            return "Auto picks Solo, Build + Review, Debate, or Parallel Waves per prompt. \(activeLead.capitalized) leads."
        case .pair:
            let peers = activeAgents.filter { $0 != activeLead }.joined(separator: ", ")
            return "\(activeLead.capitalized) implements changes; \(peers.isEmpty ? "peer" : peers) reviews the git diff until clean."
        case .debate:
            return "Each model proposes independently, cross-checks disagreements, and merges one plan before touching files."
        case .together:
            return "\(activeLead.capitalized) splits work into parallel waves on disjoint files, then everyone reviews the combined diff."
        }
    }

    private func starterButton(title: String, detail: String, prompt: String) -> some View {
        Button {
            draft = prompt
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(bodyFont(12.5, bold: true)).foregroundStyle(Color.primary)
                Text(detail).font(bodyFont(11.5)).foregroundStyle(theme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(Color.primary.opacity(0.03))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }

    // ─── One Turn ───

    private func optimisticPromptRow(_ prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("You").font(ui(11, bold: true)).foregroundStyle(accent)
                Text("Sending…").font(ui(10.5)).foregroundStyle(theme.faint)
            }
            Text(prompt)
                .font(bodyFont(13.5))
                .lineSpacing(3)
                .textSelection(.enabled)
        }
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func turnSection(_ turn: MultiAgentTurn, session cur: MultiAgentSession, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("You")
                        .font(ui(11, bold: true))
                        .foregroundStyle(accent)
                    if let route = turn.route {
                        Text(routeBadge(route))
                            .font(ui(10.5, bold: true))
                            .foregroundStyle(theme.muted)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    Spacer()
                    if turn.isRunning {
                        Button {
                            cancelTurn()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "stop.fill").font(.system(size: 8.5))
                                Text(stoppingTurn ? "Stopping…" : "Stop Turn").font(ui(11, bold: true))
                            }
                            .foregroundStyle(ansi(1))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(ansi(1).opacity(0.10))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(ansi(1).opacity(0.30), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .disabled(stoppingTurn)
                    }
                }
                Text(turn.prompt)
                    .font(bodyFont(14, bold: true))
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }
            .padding(.bottom, 2)

            if !turn.waves.isEmpty {
                wavesPlanView(turn.waves)
            }

            ForEach(turn.phases) { phase in
                if phase.kind == "merge", turn.consensus != nil, phase.isComplete {
                    EmptyView()
                } else {
                    phaseView(phase, session: cur, width: width)
                }
            }

            ForEach(turn.diffs) { diff in
                diffView(diff)
            }

            if let c = turn.consensus {
                consensusView(c)
            }

            if let awaitAct = turn.awaitingAction, !turn.finished {
                actionBar(awaitAct, turnId: turn.id)
            } else if let taken = turn.takenAction {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(ansi(2))
                    Text(taken)
                        .font(ui(11.5))
                        .foregroundStyle(theme.muted)
                }
            }

            ForEach(turn.notices) { n in
                noticeRow(n)
            }

            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
                .padding(.top, 4)
        }
    }

    private func routeBadge(_ r: MultiAgentTurn.Route) -> String {
        let name: String = switch r.how {
        case "pair": "Build + Review"
        case "debate": "Debate"
        case "together": "Work Together"
        case "solo": "Solo"
        default: r.how.capitalized
        }
        return r.why.isEmpty ? name : "\(name) · \(r.why)"
    }

    // ─── Parallel Waves Plan ───

    private func wavesPlanView(_ waves: [MultiAgentTurn.WaveStep]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Execution Plan")
                .font(ui(11, bold: true))
                .foregroundStyle(theme.muted)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(waves) { w in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("W\(w.wave)")
                            .font(codeFont(10.5))
                            .foregroundStyle(theme.faint)
                            .monospacedDigit()
                            .frame(width: 24, alignment: .leading)
                        HStack(spacing: 4) {
                            Circle().fill(agentColor(w.agent)).frame(width: 6, height: 6)
                            Text(w.agent).font(ui(11.5, bold: true))
                        }
                        .frame(width: 72, alignment: .leading)
                        if !w.scope.isEmpty && w.scope != "(unspecified)" {
                            Text(w.scope)
                                .font(codeFont(10.5))
                                .foregroundStyle(ansi(2))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Text(w.task)
                            .font(bodyFont(12))
                            .foregroundStyle(Color.primary.opacity(0.9))
                    }
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.03))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.10), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    // ─── One Phase (Round / Review / Build / Wave / Solo) ───

    @ViewBuilder
    private func phaseView(_ phase: MultiAgentTurn.Phase, session cur: MultiAgentSession, width: CGFloat) -> some View {
        let canSideBySide = phase.runs.count == 2 && width >= 820
        let sideBySide = canSideBySide && (layoutByPhase[phase.id] ?? true)
        let hasMultiple = phase.runs.count > 1

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(phase.label)
                    .font(ui(11.5, bold: true))
                    .foregroundStyle(theme.muted)
                Spacer()
                if canSideBySide {
                    HStack(spacing: 0) {
                        layoutPill("Columns", active: sideBySide) { layoutByPhase[phase.id] = true }
                        layoutPill("Tabs", active: !sideBySide) { layoutByPhase[phase.id] = false }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.16), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                }
            }

            if phase.runs.count == 1, let only = phase.runs.first {
                agentPanel(only, session: cur, inMultiPhase: false, maxTextWidth: 780)
            } else if sideBySide {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(phase.runs) { run in
                        agentPanel(run, session: cur, inMultiPhase: true, maxTextWidth: nil)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
            } else if hasMultiple {
                let chosen = selectedAgent(for: phase)
                VStack(alignment: .leading, spacing: 10) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(phase.runs) { run in
                                agentTabChip(run, session: cur, selected: run.agent == chosen, phaseId: phase.id)
                            }
                        }
                    }
                    if let activeRun = phase.runs.first(where: { $0.agent == chosen }) ?? phase.runs.first {
                        agentPanel(activeRun, session: cur, inMultiPhase: true, maxTextWidth: 780)
                    }
                }
            }
        }
    }

    private func selectedAgent(for phase: MultiAgentTurn.Phase) -> String {
        if let picked = selectedAgentByPhase[phase.id],
           phase.runs.contains(where: { $0.agent == picked }) {
            return picked
        }
        if let firstOk = phase.runs.first(where: { $0.status == .ok }) {
            return firstOk.agent
        }
        return phase.runs.first?.agent ?? ""
    }

    private func layoutPill(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(ui(10.5, bold: active))
                .foregroundStyle(paperOrMuted(active))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(active ? Color.primary.opacity(0.85) : Color.clear)
        }
        .buttonStyle(.plain)
    }

    private func agentTabChip(_ run: MultiAgentTurn.AgentRun, session cur: MultiAgentSession, selected: Bool, phaseId: String) -> some View {
        let model = modelFor(run, in: cur)
        return HStack(spacing: 6) {
            Button {
                selectedAgentByPhase[phaseId] = run.agent
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        statusGlyph(run)
                        Text(run.agent)
                            .font(ui(11.5, bold: selected))
                            .foregroundStyle(primaryOrMuted(selected))
                        elapsedLabel(run)
                        if let v = run.verdict, !v.isEmpty {
                            verdictPill(v)
                        }
                    }
                    if let model {
                        Text(model)
                            .font(codeFont(9.5))
                            .foregroundStyle(theme.faint)
                            .lineLimit(1)
                            .padding(.leading, 17)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
            }
            .buttonStyle(.plain)

            if run.status == .running {
                let isSkipping = skippingAgents.contains(run.id)
                Button {
                    skipAgent(run)
                } label: {
                    Text(isSkipping ? "Skipping…" : "Skip")
                        .font(ui(10, bold: true))
                        .foregroundStyle(theme.muted)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .disabled(isSkipping)
                .padding(.trailing, 6)
                .help("Skip \(run.agent) for this round and continue with the other models")
            }
        }
        .background(selected ? Color.primary.opacity(0.07) : Color.primary.opacity(0.02))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(selected ? agentColor(run.agent).opacity(0.75) : Color.primary.opacity(0.12), lineWidth: selected ? 1.5 : 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // ─── One Agent Response / Progress Panel ───

    @ViewBuilder
    private func agentPanel(_ run: MultiAgentTurn.AgentRun, session cur: MultiAgentSession, inMultiPhase: Bool, maxTextWidth: CGFloat?) -> some View {
        let color = agentColor(run.agent)
        let toolsOpen = expandedTools.contains(run.id)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                statusGlyph(run)
                Text(run.agent)
                    .font(ui(12.5, bold: true))
                    .foregroundStyle(Color.primary)
                if let model = modelFor(run, in: cur) {
                    Text(model)
                        .font(codeFont(10))
                        .foregroundStyle(theme.muted)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.055))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                elapsedLabel(run)
                if let v = run.verdict, !v.isEmpty {
                    verdictPill(v)
                }
                Spacer(minLength: 4)

                if !run.tools.isEmpty {
                    Button {
                        if toolsOpen { expandedTools.remove(run.id) } else { expandedTools.insert(run.id) }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: toolsOpen ? "chevron.down" : "chevron.right")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text("\(run.tools.count) \(run.tools.count == 1 ? "step" : "steps")")
                                .font(ui(10.5))
                                .monospacedDigit()
                        }
                        .foregroundStyle(theme.muted)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                }

                if run.status == .running && inMultiPhase {
                    let isSkipping = skippingAgents.contains(run.id)
                    Button {
                        skipAgent(run)
                    } label: {
                        Text(isSkipping ? "Skipping…" : "Skip")
                            .font(ui(10.5, bold: true))
                            .foregroundStyle(theme.muted)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.14), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSkipping)
                    .help("Skip \(run.agent) for this round")
                } else if !run.displayText.isEmpty {
                    copyButton(id: run.id, text: run.displayText)
                }
            }

            if run.status == .running {
                let latest = run.tools.last
                Text(latest.map { "\($0.tool) \($0.detail)" } ?? "Thinking…")
                    .font(codeFont(11))
                    .foregroundStyle(theme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if toolsOpen && !run.tools.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(run.tools.suffix(40)) { tc in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(tc.tool)
                                .font(codeFont(10.5))
                                .foregroundStyle(ansi(3))
                                .frame(minWidth: 44, alignment: .leading)
                            Text(tc.detail)
                                .font(codeFont(10.5))
                                .foregroundStyle(theme.muted)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.03))
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }

            if run.status == .skipped || run.status == .failed || run.status == .cancelled {
                HStack(spacing: 8) {
                    Image(systemName: run.status == .skipped ? "forward.end.circle" : "exclamationmark.triangle")
                        .font(.system(size: 12))
                        .foregroundStyle(ansi(3))
                    Text(run.error ?? run.status.rawValue)
                        .font(bodyFont(12))
                        .foregroundStyle(theme.muted)
                    Spacer()
                    if !cur.isBusy && run.status == .failed {
                        Button("Retry \(run.agent)") { sendLine("/retry \(run.agent)") }
                            .buttonStyle(FootButtonStyle(paper: paper))
                    }
                }
                .padding(.vertical, 4)
            } else if !run.displayText.isEmpty {
                markdownBody(run.displayText)
                    .frame(maxWidth: maxTextWidth ?? .infinity, alignment: .leading)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.02))
        .overlay(alignment: .leading) {
            Rectangle().fill(color.opacity(run.status == .running ? 0.9 : 0.65)).frame(width: 3)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.primary.opacity(0.09), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func statusGlyph(_ run: MultiAgentTurn.AgentRun) -> some View {
        switch run.status {
        case .running:
            PulseDot(color: agentColor(run.agent), size: 7, pulsing: true)
        case .ok:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(agentColor(run.agent))
        case .skipped:
            Image(systemName: "forward.end.circle")
                .font(.system(size: 11))
                .foregroundStyle(ansi(3))
        case .failed, .cancelled:
            Image(systemName: "xmark.circle")
                .font(.system(size: 11))
                .foregroundStyle(ansi(1))
        }
    }

    @ViewBuilder
    private func elapsedLabel(_ run: MultiAgentTurn.AgentRun) -> some View {
        if let el = run.elapsed {
            Text(formatSecs(el))
                .font(ui(10.5))
                .foregroundStyle(theme.faint)
                .monospacedDigit()
        } else if run.status == .running {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let s = max(0, Int(ctx.date.timeIntervalSince(run.startedAt)))
                Text(formatSecs(s))
                    .font(ui(10.5))
                    .foregroundStyle(theme.muted)
                    .monospacedDigit()
            }
        }
    }

    private var amberColor: Color {
        theme.isDark ? ansi(3) : Color(red: 0.72, green: 0.42, blue: 0.0)
    }

    private func verdictPill(_ verdict: String) -> some View {
        let positive = verdict == "AGREE" || verdict == "LGTM"
        let tint = positive ? ansi(2) : amberColor
        return HStack(spacing: 3) {
            Image(systemName: positive ? "checkmark" : "arrow.triangle.2.circlepath")
                .font(.system(size: 8.5, weight: .bold))
            Text(verdict)
                .font(ui(9.5, bold: true))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(tint.opacity(theme.isDark ? 0.14 : 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .fixedSize()
    }

    // ─── Git Diff Card ───

    private func diffView(_ diff: MultiAgentTurn.TurnDiff) -> some View {
        let open = expandedDiffs.contains(diff.id)
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if open { expandedDiffs.remove(diff.id) } else { expandedDiffs.insert(diff.id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(theme.faint)
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(ansi(2))
                    Text("Files Changed")
                        .font(ui(11.5, bold: true))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(diff.stat)
                .font(codeFont(11))
                .foregroundStyle(theme.muted)
                .textSelection(.enabled)

            if open, !diff.patchPath.isEmpty,
               let patch = try? String(contentsOfFile: diff.patchPath, encoding: .utf8), !patch.isEmpty {
                ScrollView(.horizontal, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(patch.components(separatedBy: .newlines).prefix(400).enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .font(codeFont(11))
                                .foregroundStyle(diffLineColor(line))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(10)
                .background(Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.025))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.10), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func diffLineColor(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return ansi(2) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return ansi(1) }
        if line.hasPrefix("@@") || line.hasPrefix("===") { return ansi(4) }
        return Color.primary.opacity(0.85)
    }

    // ─── Consensus / Merged Plan Card ───

    private func consensusView(_ c: MultiAgentTurn.Consensus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(ansi(2))
                Text(c.title)
                    .font(ui(13, bold: true))
                if !c.badge.isEmpty {
                    Text(c.badge)
                        .font(ui(10.5, bold: true))
                        .foregroundStyle(ansi(2))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(ansi(2).opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Spacer()
                copyButton(id: "consensus-\(c.artifact)", text: c.text, label: "Copy Plan")
            }

            markdownBody(c.text)
                .frame(maxWidth: 780, alignment: .leading)
        }
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ansi(2).opacity(0.045))
        .overlay(alignment: .leading) {
            Rectangle().fill(ansi(2)).frame(width: 3)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(ansi(2).opacity(0.28), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // ─── Post-Debate Action Bar ───

    private func actionBar(_ act: MultiAgentTurn.AwaitingAction, turnId: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if act.canReview {
                    primaryActionButton("Apply & Review") {
                        sendAction("p")
                    }
                    secondaryActionButton("Apply (\(act.lead))") {
                        sendAction("y")
                    }
                } else {
                    primaryActionButton("Apply with \(act.lead)") {
                        sendAction("y")
                    }
                }

                if act.agents.count >= 2 {
                    Menu {
                        ForEach(act.agents, id: \.self) { a in
                            Button("Apply with \(a)") { sendAction(a) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Pick Agent")
                                .font(ui(11.5, bold: true))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(theme.faint)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.primary.opacity(0.04))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.20), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(sendingAction)

                    secondaryActionButton("Steer Round…") {
                        steeringTurnId = steeringTurnId == turnId ? nil : turnId
                    }
                }

                secondaryActionButton("Keep Plan") {
                    sendAction("n")
                }

                if sendingAction {
                    Text("Sending…").font(ui(11)).foregroundStyle(theme.faint)
                }
            }

            if steeringTurnId == turnId {
                HStack(spacing: 8) {
                    TextField("What should they reconsider?", text: $steerDraft)
                        .textFieldStyle(.plain)
                        .font(bodyFont(12.5))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.primary.opacity(0.04))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.20), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .onSubmit { submitSteer() }
                    primaryActionButton("Run Next Round") { submitSteer() }
                    secondaryActionButton("Cancel") {
                        steeringTurnId = nil
                        steerDraft = ""
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private func primaryActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(ui(11.5, bold: true))
                .foregroundStyle(paper)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.primary.opacity(sendingAction ? 0.45 : 0.90))
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .disabled(sendingAction)
    }

    private func secondaryActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(ui(11.5, bold: true))
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.primary.opacity(0.04))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.20), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .disabled(sendingAction)
    }

    private func noticeRow(_ n: MultiAgentNotice) -> some View {
        let iconColor: AnyShapeStyle = n.level == "warn" ? AnyShapeStyle(ansi(3))
            : n.level == "ok" ? AnyShapeStyle(ansi(2)) : theme.faint
        return HStack(spacing: 6) {
            Image(systemName: n.level == "warn" ? "exclamationmark.circle" : n.level == "ok" ? "checkmark.circle" : "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(iconColor)
            Text(n.text)
                .font(ui(11.5))
                .foregroundStyle(theme.muted)
        }
    }

    // ─── Rich Native Markdown Rendering (Editorial Typography) ───

    @ViewBuilder
    private func markdownBody(_ text: String) -> some View {
        let blocks = cachedBlocks(text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { i in
                renderBlock(blocks[i], blockId: "\(text.hashValue)-\(i)")
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func renderBlock(_ b: ChatBlock, blockId: String) -> some View {
        switch b {
        case .heading(let level, let t):
            inlineText(t)
                .font(bodyFont(level == 1 ? 17 : level == 2 ? 15 : 13.5, bold: true))
                .foregroundStyle(Color.primary)
                .padding(.top, level <= 2 ? 6 : 2)
        case .code(let lines):
            let code = lines.joined(separator: "\n")
            ZStack(alignment: .topTrailing) {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(codeFont(11.5))
                        .foregroundStyle(ansi(2))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                copyButton(id: blockId, text: code)
                    .padding(6)
            }
            .background(Color.primary.opacity(0.05))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.09), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 5))
        case .item(let depth, let marker, let t):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(marker == "-" || marker == "*" ? "•" : marker)
                    .font(bodyFont(13, bold: true))
                    .foregroundStyle(theme.muted)
                inlineText(t)
                    .font(bodyFont(13))
                    .lineSpacing(3.5)
            }
            .padding(.leading, CGFloat(depth) * 16)
        case .quote(let t):
            inlineText(t)
                .font(bodyFont(12.5))
                .foregroundStyle(theme.muted)
                .lineSpacing(3)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle().fill(accent.opacity(0.65)).frame(width: 2)
                }
        case .rule:
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1).padding(.vertical, 4)
        case .table(let rows):
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                    ForEach(rows.indices, id: \.self) { i in
                        GridRow {
                            ForEach(rows[i].indices, id: \.self) { j in
                                inlineText(rows[i][j])
                                    .font(bodyFont(12, bold: i == 0))
                                    .monospacedDigit()
                            }
                        }
                        if i == 0 { Rectangle().fill(Color.primary.opacity(0.14)).frame(height: 1) }
                    }
                }
                .padding(8)
            }
            .background(Color.primary.opacity(0.03))
            .clipShape(RoundedRectangle(cornerRadius: 5))
        case .text(let t):
            inlineText(t)
                .font(bodyFont(13))
                .lineSpacing(3.5)
        }
    }

    private func cachedBlocks(_ text: String) -> [ChatBlock] {
        if let hit = mdCache.blocks[text] { return hit }
        let parsed = ChatMarkdown.blocks(text)
        mdCache.blocks[text] = parsed
        return parsed
    }

    private func inlineText(_ s: String) -> Text {
        let key = (cwd ?? "") + "\u{0}" + s
        if let hit = mdCache.inlines[key] { return Text(hit) }
        var a = (try? AttributedString(markdown: s, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
        linkify(&a)
        for run in a.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                a[run.range].font = codeFont(11.5)
                a[run.range].foregroundColor = ansi(2)
                a[run.range].backgroundColor = Color.primary.opacity(0.06)
            } else if run.link != nil {
                a[run.range].foregroundColor = ansi(4)
                a[run.range].underlineStyle = .single
            }
        }
        mdCache.inlines[key] = a
        return Text(a)
    }

    private func linkify(_ a: inout AttributedString) {
        let text = String(a.characters)
        let all = NSRange(location: 0, length: (text as NSString).length)
        func link(_ r: NSRange, _ url: URL) {
            guard let sr = Range(r, in: text), let ar = Range<AttributedString.Index>(sr, in: a),
                  a[ar].runs.allSatisfy({ $0.link == nil }) else { return }
            a[ar].link = url
        }
        for m in KnifeTermView.urlDetector?.matches(in: text, range: all) ?? [] {
            if let url = m.url { link(m.range, url) }
        }
        let found = KnifeTermView.fileLinks(in: text) {
            KnifeTermView.fileLink(token: $0, at: NSRange(location: 0, length: ($0 as NSString).length), cwd: cwd)
        }
        for (url, lineRef, r, _) in found {
            link(r, lineRef.flatMap { URL(string: url.absoluteString + "#" + $0) } ?? url)
        }
    }

    private var openLinks: OpenURLAction {
        OpenURLAction { url in
            guard url.isFileURL else { return .systemAction }
            tab.view.openLink(URL(fileURLWithPath: url.path), lineRef: url.fragment,
                              reveal: NSEvent.modifierFlags.contains(.option))
            return .handled
        }
    }

    private func copyButton(id: String, text: String, label: String = "Copy") -> some View {
        let done = copiedId == id
        let fg: AnyShapeStyle = done ? AnyShapeStyle(ansi(2)) : theme.muted
        return Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copiedId = id
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if copiedId == id { copiedId = nil }
            }
        } label: {
            Text(done ? "Copied" : label)
                .font(ui(10, bold: true))
                .foregroundStyle(fg)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
    }

    // ─── Bottom Composer ───

    private func composerBar(_ cur: MultiAgentSession) -> some View {
        MultiAgentComposer(
            font: bodyFont(13),
            monoFont: codeFont(11),
            controller: controller,
            agents: activeAgents,
            accent: accent,
            paper: paper,
            muted: theme.muted,
            isBusy: cur.isBusy,
            awaitingAction: cur.pendingActionTurn != nil,
            history: promptHistory,
            draft: $draft,
            dropped: $dropped,
            onStop: { cancelTurn() },
            onSend: { text in submitComposer(text) }
        )
    }

    // ─── Actions & Script IPC ───

    private func submitComposer(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if displayedSession.pendingActionTurn != nil {
            sendAction("r " + trimmed.replacingOccurrences(of: "\n", with: " "))
            return
        }
        if !trimmed.hasPrefix("/") {
            pendingPrompt = trimmed
            pinnedToBottom = true
        }
        sendPromptToPTY(trimmed)
    }

    private func submitSteer() {
        let note = steerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        steeringTurnId = nil
        steerDraft = ""
        sendAction(note.isEmpty ? "r" : "r " + note)
    }

    private func sendAction(_ cmd: String) {
        sendingAction = true
        sendLine(cmd)
    }

    private func switchMode(_ m: TeamMode) {
        tab.mode = m
        if displayedSession.turns.isEmpty && displayedSession.agents.isEmpty {
            AppModel.shared.setMode(m, in: tab)
        } else {
            sendLine("/mode " + m.rawValue)
        }
    }

    private func sendLine(_ line: String) {
        tab.startDeferred()
        tab.view.send(txt: line + "\r")
    }

    private func sendPromptToPTY(_ text: String) {
        tab.startDeferred()
        let cleaned = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        tab.view.send(txt: "\u{1b}[200~" + cleaned + "\u{1b}[201~")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            tab.view.send(txt: "\r")
        }
    }

    private func skipAgent(_ run: MultiAgentTurn.AgentRun) {
        guard let dir = debateDir else { return }
        skippingAgents.insert(run.id)
        let ctrlDir = dir + "/control"
        try? FileManager.default.createDirectory(atPath: ctrlDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: ctrlDir + "/skip.\(run.agent)", contents: Data())
    }

    private func cancelTurn() {
        stoppingTurn = true
        if let dir = debateDir {
            let ctrlDir = dir + "/control"
            try? FileManager.default.createDirectory(atPath: ctrlDir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: ctrlDir + "/cancel", contents: Data())
        } else {
            tab.view.send(txt: "\u{03}")
        }
    }

    private func scrollBottom(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
        }
    }

    private func agentColor(_ agent: String) -> Color {
        switch agent {
        case "claude": return amberColor
        case "codex":  return ansi(4)
        case "agy":    return ansi(6)
        case "gemini": return ansi(5)
        default:       return accent
        }
    }

    private func formatSecs(_ s: Int) -> String {
        if s < 60 { return "\(s)s" }
        return "\(s / 60)m \(s % 60)s"
    }
}

// ─── Multi-Agent Composer (multi-line, slash autocomplete, ↑/↓ recall, ⌘S stash) ───

private struct MultiAgentComposer: View {
    let font: Font
    let monoFont: Font
    let controller: KnifeWindowController
    let agents: [String]
    let accent: Color
    let paper: Color
    let muted: AnyShapeStyle
    let isBusy: Bool
    let awaitingAction: Bool
    let history: [String]
    @Binding var draft: String
    @Binding var dropped: String
    let onStop: () -> Void
    let onSend: (String) -> Void

    @AppStorage("promptStash") private var stashed = ""
    @FocusState private var focused: Bool
    @State private var pick = 0
    @State private var recall: Int?

    private var commands: [(cmd: String, hint: String)] {
        var base: [(String, String)] = [
            ("pair", "lead builds, peer reviews diff"),
            ("debate", "propose, cross-check, merge plan"),
            ("together", "parallel waves on disjoint files"),
            ("solo", "lead handles it alone"),
            ("swap", "rotate lead model"),
            ("mode", "set default mode (auto|pair|debate|together)"),
            ("model", "set agent model (/model <agent> <model>)"),
            ("effort", "set agent effort (/effort <agent> <level>)"),
            ("retry", "re-enable skipped agents"),
            ("reset", "clear persisted agent contexts"),
        ]
        for a in agents {
            base.append((a, "ask \(a) directly"))
        }
        return base
    }

    private var typingCommand: String? {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) else { return nil }
        return String(draft.dropFirst())
    }

    private var matches: [(cmd: String, hint: String)] {
        guard let t = typingCommand else { return [] }
        return t.isEmpty ? commands : commands.filter { $0.cmd.hasPrefix(t) || $0.cmd.contains(t) }
    }

    private func recallStep(_ d: Int) -> Bool {
        if let r = recall, r < history.count, draft == history[r] {
            let n = max(0, r + d)
            recall = n < history.count ? n : nil
            draft = n < history.count ? history[n] : ""
            return true
        }
        guard d < 0, draft.isEmpty, let newest = history.last else { return false }
        recall = history.count - 1
        draft = newest
        return true
    }

    private func stash() {
        var all = stashed.isEmpty ? [] : stashed.components(separatedBy: "\u{1E}")
        if draft.isEmpty {
            guard let top = all.popLast() else { NSSound.beep(); return }
            draft = top
        } else {
            all.append(draft)
            draft = ""
        }
        stashed = all.joined(separator: "\u{1E}")
        recall = nil
        focused = true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !matches.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(matches.prefix(8).enumerated()), id: \.element.cmd) { i, item in
                        HStack(spacing: 10) {
                            Text("/" + item.cmd)
                                .font(monoFont)
                                .foregroundStyle(i == pick ? accent : Color.primary)
                            Text(item.hint)
                                .font(ui(11))
                                .foregroundStyle(muted)
                            Spacer()
                        }
                        .padding(.horizontal, 16).padding(.vertical, 4)
                        .background(i == pick ? Color.primary.opacity(0.06) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { complete(item.cmd) }
                    }
                }
                .padding(.vertical, 4)
                .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1) }
            }

            HStack(alignment: .bottom, spacing: 10) {
                TextField(
                    awaitingAction ? "Type a steering note for another round, or pick an action above…"
                        : "Message the team… (/pair, /debate, /together, /solo)",
                    text: $draft,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(font)
                .lineLimit(1...6)
                .focused($focused)
                .padding(.leading, 16).padding(.vertical, 11)
                .onChange(of: draft) { pick = 0 }
                .onKeyPress(.upArrow) {
                    if recallStep(-1) { return .handled }
                    guard !matches.isEmpty else { return .ignored }
                    pick = max(0, pick - 1); return .handled
                }
                .onKeyPress(.downArrow) {
                    if recallStep(1) { return .handled }
                    guard !matches.isEmpty else { return .ignored }
                    pick = min(matches.prefix(8).count - 1, pick + 1); return .handled
                }
                .onKeyPress(.tab) {
                    guard !matches.isEmpty else { return .ignored }
                    complete(matches[pick].cmd); return .handled
                }
                .onKeyPress(.escape) {
                    guard !matches.isEmpty else { return .ignored }
                    draft = ""; return .handled
                }
                .onChange(of: dropped) {
                    guard !dropped.isEmpty else { return }
                    if !draft.isEmpty && !draft.hasSuffix(" ") { draft += " " }
                    draft += dropped; dropped = ""; focused = true
                }
                .onSubmit {
                    guard !draft.isEmpty, !isBusy else { return }
                    if let t = typingCommand, !matches.isEmpty, matches[pick].cmd != t {
                        complete(matches[pick].cmd); return
                    }
                    let text = draft
                    draft = ""; recall = nil
                    onSend(text)
                }
                .onReceive(NotificationCenter.default.publisher(for: .knifeChatInsert)) { note in
                    guard note.object as? KnifeWindowController === controller,
                          let text = note.userInfo?["text"] as? String else { return }
                    draft += text
                    focused = true
                }

                HStack(spacing: 8) {
                    let n = stashed.isEmpty ? 0 : stashed.components(separatedBy: "\u{1E}").count
                    Button(draft.isEmpty && n > 0 ? "Unstash \(n)" : "Stash", action: stash)
                        .buttonStyle(.plain)
                        .font(ui(10.5))
                        .foregroundStyle(muted)
                        .keyboardShortcut("s", modifiers: .command)
                        .help("Save draft for later, or restore when empty  ⌘S")

                    if isBusy {
                        Button(action: onStop) {
                            HStack(spacing: 4) {
                                Image(systemName: "stop.fill").font(.system(size: 8.5))
                                Text("Stop").font(ui(11, bold: true))
                            }
                            .foregroundStyle(paper)
                            .padding(.horizontal, 11).padding(.vertical, 5)
                            .background(Color.primary.opacity(0.85))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                    } else {
                        let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        Button {
                            guard !empty else { return }
                            let text = draft
                            draft = ""; recall = nil
                            onSend(text)
                        } label: {
                            Text(awaitingAction ? "Steer" : "Send")
                                .font(ui(11, bold: true))
                                .foregroundStyle(empty ? muted : AnyShapeStyle(paper))
                                .padding(.horizontal, 11).padding(.vertical, 5)
                                .background(Color.primary.opacity(empty ? 0.08 : 0.90))
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(empty ? 0.14 : 0), lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .disabled(empty)
                    }
                }
                .padding(.trailing, 12).padding(.bottom, 8)
            }
        }
    }

    private func complete(_ c: String) {
        if c == "swap" || c == "reset" || c == "retry" {
            draft = "/" + c
        } else {
            draft = "/" + c + " "
        }
        pick = 0
    }
}
