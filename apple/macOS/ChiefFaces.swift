import AppKit
import SwiftUI
import KnifeKit

// ─── Pure stateless Chief UI faces: drawn identically by ChiefView and `--qa chief` ───
// Matches Knife Terminal's existing aesthetic (Helvetica Now + JetBrains Mono + TermTheme),
// with zero subprocesses in `body`, WCAG AA contrast, monospaced digits, and 200% text scaling.

struct ChiefActions {
    var onToggleMode: (ChiefMode) -> Void = { _ in }
    var onStartDaemon: () -> Void = {}
    var onSelectProject: (String?) -> Void = { _ in }
    var onDispatchGoal: (String, String?, String?, String) -> Void = { _, _, _, _ in }
    var onDispatchGoalBatch: ([String], String?, String?, String) -> Void = { _, _, _, _ in }
    var onApproveDecision: (ChiefDecision) -> Void = { _ in }
    var onEditDecision: (ChiefDecision, String) -> Void = { _, _ in }
    var onTakeOverDecision: (ChiefDecision) -> Void = { _ in }
    var onOpenWorktreeDecision: (ChiefDecision) -> Void = { _ in }
    var onRetryVerifyDecision: (ChiefDecision) -> Void = { _ in }
    var onDismissDecision: (ChiefDecision) -> Void = { _ in }
    var onCreateCombinedPr: (String) -> Void = { _ in }
    var onOpenIntegration: (String) -> Void = { _ in }
    var onSyncIntegration: (String) -> Void = { _ in }
    var onResetIntegration: (String) -> Void = { _ in }
    var onJumpToTab: (Int) -> Void = { _ in }
    var onOpenExternalApp: (String) -> Void = { _ in }
    var onOpenURL: (URL) -> Void = { _ in }
    var onToggleAutonomy: (ChiefThread) -> Void = { _ in }
    var onInterruptThread: (ChiefThread) -> Void = { _ in }
    var onOpenAudit: () -> Void = {}
}

struct ChiefContentFace: View {
    let snapshot: ChiefSnapshot
    let selectedProjectKey: String?
    let connected: Bool
    let starting: Bool
    let errorMessage: String?
    let orderedDecisionIds: [String]
    let knownRepos: [String]
    @Binding var goalPrompt: String
    @Binding var goalRepo: String
    @Binding var goalRuntime: String
    @Binding var runtimeFilter: String
    @Binding var replyDrafts: [String: String]
    @Binding var editingDecisionId: String?
    let actions: ChiefActions

    @ObservedObject private var theme = AppModel.shared.theme
    @Environment(\.boardScale) private var scale

    private var surfaceBg: Color {
        Color.primary.opacity(theme.isDark ? 0.055 : 0.035)
    }

    private var cardBorder: Color {
        Color.primary.opacity(theme.isDark ? 0.14 : 0.12)
    }

    // WCAG AA contrast-calibrated semantic accents for light and dark surfaces
    private var semanticGreen: Color {
        theme.isDark ? Color(red: 0.35, green: 0.85, blue: 0.55) : Color(red: 0.08, green: 0.48, blue: 0.24)
    }

    private var semanticAmber: Color {
        theme.isDark ? Color(red: 0.96, green: 0.68, blue: 0.22) : Color(red: 0.66, green: 0.33, blue: 0.0)
    }

    private var semanticRed: Color {
        theme.isDark ? Color(red: 0.97, green: 0.46, blue: 0.46) : Color(red: 0.72, green: 0.11, blue: 0.14)
    }

    private func chiefButton(
        _ title: String,
        primary: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let usePrimaryFill = primary && !disabled
        return Button(action: action) {
            Text(title)
                .font(ui(11.5 * scale, bold: primary))
                .padding(.horizontal, 10 * scale)
                .padding(.vertical, 5 * scale)
                .frame(minHeight: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(usePrimaryFill ? theme.accentColor.opacity(0.92) : surfaceBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(usePrimaryFill ? Color.clear : cardBorder, lineWidth: 1)
                )
                .foregroundStyle(
                    usePrimaryFill
                        ? (theme.isDark ? Color.black.opacity(0.92) : Color.white)
                        : Color.primary.opacity(disabled ? 0.45 : 0.92)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var scopedData: (project: ChiefProjectIntegration?, goals: [ChiefGoal], threads: [ChiefThread], decisions: [ChiefDecision]) {
        snapshot.scoped(to: selectedProjectKey)
    }

    private var orderedDecisions: [ChiefDecision] {
        let scoped = scopedData.decisions
        let byId = Dictionary(scoped.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let ordered = orderedDecisionIds.compactMap { byId[$0] }
        return ordered.isEmpty ? scoped : ordered
    }

    private var filteredThreads: [ChiefThread] {
        let base = scopedData.threads
        if runtimeFilter == "all" { return base }
        return base.filter { $0.runtime.rawValue == runtimeFilter }
    }

    private var parsedIdeaLines: [String] {
        goalPrompt
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18 * scale) {
                headerStrip
                if !snapshot.projects.isEmpty || selectedProjectKey != nil {
                    projectSwitcherBar
                }
                if let errorMessage, !errorMessage.isEmpty {
                    errorBanner(errorMessage)
                }
                if let project = scopedData.project {
                    projectIntegrationCard(project)
                }
                goalComposer
                needsYouSection
                if !scopedData.goals.isEmpty {
                    goalsSection
                }
                threadsSection
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: theme.nsColor(theme.current.background)))
    }

    // ─── Header Strip ───

    private var headerStrip: some View {
        let stacked = scale >= 1.5
        return Group {
            if stacked {
                VStack(alignment: .leading, spacing: 8) {
                    headerLeft
                    headerRight
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    headerLeft
                    Spacer(minLength: 12)
                    headerRight
                }
            }
        }
        .padding(.bottom, 4)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)
        }
    }

    private var headerLeft: some View {
        HStack(spacing: 10) {
            Text(scopedData.project.map { "Chief · \($0.repoName)" } ?? "Chief")
                .font(ui(15 * scale, bold: true))
                .foregroundStyle(.primary)

            statusPill

            if connected {
                Text("\(snapshot.activeSpawnedCount)/\(snapshot.maxConcurrentSpawned) workers")
                    .font(ui(11.5 * scale).monospacedDigit())
                    .foregroundStyle(theme.muted)
            }
        }
    }

    // ─── Project Switcher Strip ───

    private var projectSwitcherBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                projectPill(
                    title: "All Projects",
                    count: snapshot.threads.count,
                    alert: !snapshot.decisions.isEmpty,
                    active: selectedProjectKey == nil
                ) {
                    actions.onSelectProject(nil)
                }

                ForEach(snapshot.projects) { proj in
                    projectPill(
                        title: proj.repoName,
                        count: proj.activeThreadCount,
                        alert: !proj.overlapWarnings.isEmpty || proj.openDecisionCount > 0 || proj.status == .conflict || proj.status == .failed,
                        active: selectedProjectKey == proj.projectKey
                    ) {
                        actions.onSelectProject(proj.projectKey)
                    }
                }
            }
        }
    }

    private func projectPill(title: String, count: Int, alert: Bool, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if alert {
                    Circle().fill(semanticAmber).frame(width: 6, height: 6)
                }
                Text(title)
                    .font(ui(11.5 * scale, bold: active))
                Text("\(count)")
                    .font(ui(10.5 * scale).monospacedDigit())
                    .foregroundStyle(theme.muted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(active ? Color.primary.opacity(theme.isDark ? 0.16 : 0.12) : surfaceBg))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(active ? Color.primary.opacity(0.28) : cardBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // ─── Per-Project Integration Refinery & File-Overlap Radar Card ───

    private func projectIntegrationCard(_ project: ChiefProjectIntegration) -> some View {
        let statusColor: Color = {
            switch project.status {
            case .green: semanticGreen
            case .conflict, .failed: semanticRed
            case .merging, .verifying, .fixing: theme.accentColor
            case .idle: .secondary
            }
        }()

        return VStack(alignment: .leading, spacing: 10 * scale) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(project.status.label)
                        .font(ui(11 * scale, bold: true))
                        .foregroundStyle(statusColor)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(statusColor.opacity(0.15)))

                Text("\(project.integrationBranch) → \(project.baseRef)")
                    .font(Font.custom("JetBrainsMono-Regular", size: 11 * scale))
                    .foregroundStyle(theme.muted)

                Spacer()

                if let pr = project.prUrl, let url = URL(string: pr) {
                    Button("Open Combined PR") { actions.onOpenURL(url) }
                        .buttonStyle(.plain)
                        .font(ui(11.5 * scale, bold: true))
                        .foregroundStyle(theme.accentColor)
                }
            }

            if !project.mergedBranches.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Integrated Ideas (\(project.mergedBranches.count))")
                        .font(ui(10.5 * scale, bold: true))
                        .foregroundStyle(theme.muted)
                    ForEach(project.mergedBranches) { b in
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 10 * scale))
                                .foregroundStyle(semanticGreen)
                            Text(b.title)
                                .font(ui(11.5 * scale, bold: true))
                                .lineLimit(1)
                            Text(b.branch)
                                .font(Font.custom("JetBrainsMono-Regular", size: 10.5 * scale))
                                .foregroundStyle(theme.muted)
                                .lineLimit(1)
                        }
                    }
                }
            } else {
                Text("Concurrent ideas build in isolated worktrees and auto-merge into \(project.integrationBranch) for combined verification as each finishes.")
                    .font(ui(11.5 * scale))
                    .foregroundStyle(theme.muted)
            }

            if !project.overlapWarnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5 * scale))
                            .foregroundStyle(semanticAmber)
                        Text("Live File-Overlap Radar (\(project.overlapWarnings.count))")
                            .font(ui(11 * scale, bold: true))
                            .foregroundStyle(semanticAmber)
                    }
                    ForEach(project.overlapWarnings.prefix(5)) { warn in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(warn.file)
                                .font(Font.custom("JetBrainsMono-Regular", size: 11 * scale))
                                .foregroundStyle(.primary)
                            Text("edited by " + warn.threads.map(\.title).joined(separator: " + "))
                                .font(ui(11 * scale))
                                .foregroundStyle(theme.muted)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(semanticAmber.opacity(0.11)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(semanticAmber.opacity(0.35), lineWidth: 1))
            }

            if let err = project.lastError, !err.isEmpty {
                Text(err)
                    .font(Font.custom("JetBrainsMono-Regular", size: 11 * scale))
                    .foregroundStyle(semanticRed)
                    .lineLimit(4)
            }

            HStack(spacing: 8) {
                if !project.mergedBranches.isEmpty {
                    chiefButton(
                        "Create Combined Draft PR",
                        primary: project.status == .green,
                        disabled: !connected || project.status != .green
                    ) {
                        actions.onCreateCombinedPr(project.projectKey)
                    }
                }
                chiefButton("Open Integration Worktree", disabled: !connected) {
                    actions.onOpenIntegration(project.projectKey)
                }
                chiefButton("Sync Integration", disabled: !connected) {
                    actions.onSyncIntegration(project.projectKey)
                }
                Spacer(minLength: 4)
                if !project.mergedBranches.isEmpty || project.status == .conflict || project.status == .failed {
                    Button("Reset") {
                        actions.onResetIntegration(project.projectKey)
                    }
                    .buttonStyle(.plain)
                    .font(ui(11 * scale))
                    .foregroundStyle(theme.muted)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(surfaceBg))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(statusColor.opacity(0.35), lineWidth: 1))
    }

    @ViewBuilder
    private var statusPill: some View {
        if connected {
            let isLive = snapshot.mode != .shadow
            Button {
                // On is `jobs`: a click never hands Chief the tabs Eddie works in. Full autopilot is `chief mode live`.
                actions.onToggleMode(isLive ? .shadow : .jobs)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isLive ? "bolt.circle.fill" : "eye.fill")
                        .font(.system(size: 10 * scale))
                    Text(snapshot.mode == .live ? "Live Autopilot" : isLive ? "Doing Jobs" : "Shadow Mode")
                        .font(ui(11 * scale, bold: true))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isLive ? theme.accentColor.opacity(0.18) : surfaceBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isLive ? theme.accentColor.opacity(0.55) : cardBorder, lineWidth: 1)
                )
                .foregroundStyle(isLive ? theme.accentColor : .primary)
            }
            .buttonStyle(.plain)
            .help(isLive ? "Switch to Shadow Mode (observe & log only)" : "Let Chief do the jobs you give it. It only watches your other tabs")
        } else {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "circle.slash")
                        .font(.system(size: 10 * scale))
                    Text("Daemon Offline")
                        .font(ui(11 * scale, bold: true))
                }
                .foregroundStyle(theme.muted)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(surfaceBg))

                Button {
                    actions.onStartDaemon()
                } label: {
                    Text(starting ? "Starting…" : "Start Chief")
                        .font(ui(11 * scale, bold: true))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(starting)
            }
        }
    }

    private var headerRight: some View {
        HStack(spacing: 10) {
            if connected {
                let count = snapshot.threads.count
                Text("\(count) \(count == 1 ? "thread" : "threads") tracked")
                    .font(ui(11.5 * scale).monospacedDigit())
                    .foregroundStyle(theme.muted)
            }
            Button(action: actions.onOpenAudit) {
                HStack(spacing: 5) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 11 * scale))
                    Text("Audit Trail")
                        .font(ui(11.5 * scale))
                    if !snapshot.recentAudit.isEmpty {
                        Text("\(snapshot.recentAudit.count)")
                            .font(ui(10.5 * scale).monospacedDigit())
                            .foregroundStyle(theme.muted)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(surfaceBg))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(cardBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
    }

    private func errorBanner(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(msg)
                .font(ui(12 * scale))
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.35), lineWidth: 1))
    }

    // ─── Band 1: Goal / Multi-Idea Composer ───

    private var goalComposer: some View {
        let scopedProject = scopedData.project
        let lines = parsedIdeaLines
        let labelText = scopedProject.map { "Spawn Concurrent Ideas in \($0.repoName) (one per line)" } ?? "Dispatch Outcome Goal"
        return VStack(alignment: .leading, spacing: 8 * scale) {
            Text(labelText)
                .font(ui(11 * scale, bold: true))
                .foregroundStyle(theme.muted)

            let stacked = scale >= 1.5 || scopedProject != nil
            Group {
                if stacked {
                    VStack(alignment: .leading, spacing: 8) {
                        goalInputField
                        HStack(spacing: 8) {
                            if scopedProject == nil { repoPicker }
                            runtimePicker
                            Spacer(minLength: 4)
                            dispatchButton(count: lines.count)
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        goalInputField
                        repoPicker
                        runtimePicker
                        dispatchButton(count: lines.count)
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(surfaceBg))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(cardBorder, lineWidth: 1))
    }

    private var goalInputField: some View {
        TextField(
            scopedData.project != nil
                ? "Type one idea, or paste multiple lines to launch parallel worktrees…"
                : "Describe the outcome and verification bar…",
            text: $goalPrompt,
            axis: .vertical
        )
            .textFieldStyle(.plain)
            .font(ui(13 * scale))
            .lineLimit(scopedData.project != nil ? 2...6 : 1...3)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: theme.nsColor(theme.current.background)))
            )
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(cardBorder, lineWidth: 1))
            .onSubmit {
                submitGoal()
            }
    }

    private var repoPicker: some View {
        Picker("Repo", selection: $goalRepo) {
            Text("Auto repo").tag("")
            ForEach(knownRepos, id: \.self) { path in
                Text(URL(fileURLWithPath: path).lastPathComponent).tag(path)
            }
        }
        .labelsHidden()
        .frame(maxWidth: 150 * scale)
        .controlSize(.regular)
    }

    private var runtimePicker: some View {
        Picker("Runtime", selection: $goalRuntime) {
            Text("Auto").tag("auto")
            Text("Claude").tag("claude")
            Text("Antigravity").tag("agy")
            Text("Codex").tag("codex")
        }
        .labelsHidden()
        .frame(maxWidth: 120 * scale)
        .controlSize(.regular)
    }

    private func dispatchButton(count: Int) -> some View {
        let isDisabled = !connected || count == 0
        let label = count > 1 ? "Spawn \(count) Ideas" : (scopedData.project != nil ? "Spawn Idea" : "Dispatch Goal")
        return chiefButton(label, primary: true, disabled: isDisabled) {
            submitGoal()
        }
    }

    private func submitGoal() {
        let lines = parsedIdeaLines
        guard connected, !lines.isEmpty else { return }
        let targetKey = scopedData.project?.projectKey ?? selectedProjectKey
        let targetRepo = scopedData.project?.repoPath ?? (goalRepo.isEmpty ? nil : goalRepo)
        if lines.count > 1 {
            actions.onDispatchGoalBatch(lines, targetKey, targetRepo, goalRuntime)
        } else {
            actions.onDispatchGoal(lines[0], targetKey, targetRepo, goalRuntime)
        }
        goalPrompt = ""
    }

    // ─── Band 2: Needs You (Batched Decision Inbox) ───

    private var needsYouSection: some View {
        let items = orderedDecisions
        return Group {
            if items.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(theme.muted)
                    Text(
                        connected
                            ? "All clear — Chief is supervising \(snapshot.threads.count) active \(snapshot.threads.count == 1 ? "thread" : "threads")."
                            : "Start Chief to monitor Claude Code, Antigravity, and Codex threads in one place."
                    )
                    .font(ui(12 * scale))
                    .foregroundStyle(theme.muted)
                }
                .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 10 * scale) {
                    sectionHeader("Needs You", count: items.count)
                    ForEach(items) { dec in
                        decisionCard(dec)
                    }
                }
            }
        }
    }

    private func decisionCard(_ dec: ChiefDecision) -> some View {
        let thread = snapshot.threads.first { $0.id == dec.threadId }
        let isEditing = editingDecisionId == dec.id
        let draftBinding = Binding<String>(
            get: { replyDrafts[dec.id] ?? dec.proposedAction ?? "" },
            set: { replyDrafts[dec.id] = $0 }
        )

        return VStack(alignment: .leading, spacing: 8 * scale) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                provenanceBadge(dec.kind)
                if let thread {
                    runtimeBadge(thread.runtime)
                    Text(thread.repoDisplayName + (thread.gitBranch.map { " · \($0)" } ?? ""))
                        .font(ui(11 * scale))
                        .foregroundStyle(theme.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }

            Text(dec.title)
                .font(ui(13 * scale, bold: true))
                .foregroundStyle(.primary)

            Text(dec.detail)
                .font(Font.custom("JetBrainsMono-Regular", size: 11.5 * scale))
                .foregroundStyle(.primary.opacity(0.88))
                .lineLimit(6)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: theme.nsColor(theme.current.background)))
                )

            if let proposed = dec.proposedAction, !proposed.isEmpty, !isEditing {
                HStack(alignment: .top, spacing: 6) {
                    Text(dec.provenance == "ai_drafted" ? "AI draft:" : "Proposed:")
                        .font(ui(11 * scale, bold: true))
                        .foregroundStyle(theme.muted)
                    Text(proposed)
                        .font(ui(11.5 * scale))
                        .foregroundStyle(.primary.opacity(0.9))
                        .lineLimit(3)
                }
            }

            if isEditing {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Custom reply")
                        .font(ui(10.5 * scale, bold: true))
                        .foregroundStyle(theme.muted)
                    TextField("Write the exact reply to send…", text: draftBinding)
                        .textFieldStyle(.plain)
                        .font(ui(12 * scale))
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(nsColor: theme.nsColor(theme.current.background)))
                        )
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(cardBorder, lineWidth: 1))
                    HStack(spacing: 8) {
                        chiefButton(
                            "Send Reply",
                            primary: true,
                            disabled: draftBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            actions.onEditDecision(dec, draftBinding.wrappedValue)
                            editingDecisionId = nil
                            replyDrafts.removeValue(forKey: dec.id)
                        }

                        chiefButton("Cancel") {
                            editingDecisionId = nil
                        }
                    }
                }
            } else {
                decisionButtons(dec, thread: thread)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(surfaceBg))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(decisionAccent(dec.kind).opacity(0.45), lineWidth: 1)
        )
    }

    private func decisionButtons(_ dec: ChiefDecision, thread: ChiefThread?) -> some View {
        let primaryLabel = dec.kind == .readyToReview ? "Create Draft PR" : "Approve & Send"
        let hasApproveTarget = dec.actionJson?.type == "tab_key"
            || dec.actionJson?.type == "tab_type"
            || dec.actionJson?.type == "create_pr"
        // HIG: never style a hard-stop/destructive approval as the primary filled button
        let isSafePrimary = dec.kind == .readyToReview

        return HStack(spacing: 8) {
            if hasApproveTarget {
                chiefButton(primaryLabel, primary: isSafePrimary) {
                    actions.onApproveDecision(dec)
                }
            }

            if dec.kind == .verifyFailed {
                chiefButton("Retry Verify", primary: true) {
                    actions.onRetryVerifyDecision(dec)
                }
            }

            if thread?.knifeTabId != nil && dec.kind != .readyToReview {
                chiefButton("Edit Reply…") {
                    editingDecisionId = dec.id
                }
            }

            if dec.kind == .readyToReview, dec.actionJson?.dir != nil {
                chiefButton("Open Worktree") {
                    actions.onOpenWorktreeDecision(dec)
                }
            } else if let tabId = thread?.knifeTabId ?? dec.actionJson?.tabId {
                chiefButton("Jump to Tab") {
                    actions.onJumpToTab(tabId)
                }
            } else if let appName = dec.actionJson?.appName {
                chiefButton("Open \(appName)") {
                    actions.onOpenExternalApp(appName)
                }
            }

            if dec.threadId != nil && dec.kind != .readyToReview {
                chiefButton("Take Over") {
                    actions.onTakeOverDecision(dec)
                }
            }

            Spacer(minLength: 4)

            Button("Dismiss") {
                actions.onDismissDecision(dec)
            }
            .buttonStyle(.plain)
            .font(ui(11.5 * scale))
            .foregroundStyle(theme.muted)
            .padding(.horizontal, 6)
            .frame(minHeight: 28)
        }
    }

    // ─── Band 3A: Active Goals ───

    private var goalsSection: some View {
        let items = scopedData.goals
        return VStack(alignment: .leading, spacing: 8 * scale) {
            sectionHeader("Active Goals", count: items.count)
            VStack(spacing: 0) {
                ForEach(Array(items.prefix(8).enumerated()), id: \.element.id) { idx, goal in
                    HStack(spacing: 10) {
                        Text(goal.status.replacingOccurrences(of: "_", with: " "))
                            .font(ui(10.5 * scale, bold: true))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(surfaceBg))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(cardBorder, lineWidth: 1))
                        Text(goal.title)
                            .font(ui(12 * scale, bold: true))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if let pr = goal.prUrl, let url = URL(string: pr) {
                            Button("Open PR") {
                                actions.onOpenURL(url)
                            }
                            .buttonStyle(.plain)
                            .font(ui(11 * scale, bold: true))
                            .foregroundStyle(theme.accentColor)
                        }
                        Text(goal.preferredRuntime)
                            .font(ui(11 * scale))
                            .foregroundStyle(theme.muted)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    if idx < min(items.count, 8) - 1 {
                        Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(surfaceBg))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(cardBorder, lineWidth: 1))
        }
    }

    // ─── Band 3B: Managed Threads Ledger ───

    private var threadsSection: some View {
        VStack(alignment: .leading, spacing: 8 * scale) {
            HStack(spacing: 10) {
                sectionHeader("Managed Threads", count: filteredThreads.count)
                Spacer()
                HStack(spacing: 4) {
                    ForEach(["all", "claude", "agy", "codex"], id: \.self) { key in
                        let active = runtimeFilter == key
                        Button {
                            runtimeFilter = key
                        } label: {
                            Text(key == "all" ? "All" : key == "agy" ? "Antigravity" : key.capitalized)
                                .font(ui(11 * scale, bold: active))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 5).fill(active ? Color.primary.opacity(0.14) : Color.clear))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if filteredThreads.isEmpty {
                Text("No active threads for this filter.")
                    .font(ui(12 * scale))
                    .foregroundStyle(theme.muted)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(filteredThreads.enumerated()), id: \.element.id) { idx, thread in
                        threadRow(thread)
                        if idx < filteredThreads.count - 1 {
                            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(surfaceBg))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(cardBorder, lineWidth: 1))
            }
        }
    }

    private func threadRow(_ thread: ChiefThread) -> some View {
        let nowMs = Date().timeIntervalSince1970 * 1000
        let focusProtected = thread.isFocusProtected(nowMs: nowMs)

        return HStack(alignment: .center, spacing: 10) {
            runtimeBadge(thread.runtime)
                .frame(width: 96 * scale, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(thread.title)
                        .font(ui(12.5 * scale, bold: true))
                        .lineLimit(1)
                    if thread.host == "knife-tab", let tabId = thread.knifeTabId {
                        Text("tab \(tabId)")
                            .font(ui(10 * scale).monospacedDigit())
                            .foregroundStyle(theme.muted)
                    } else {
                        Text("standalone")
                            .font(ui(10 * scale))
                            .foregroundStyle(theme.muted)
                    }
                }
                HStack(spacing: 6) {
                    Text(thread.repoDisplayName)
                        .font(ui(11 * scale))
                        .foregroundStyle(theme.muted)
                    if let branch = thread.gitBranch {
                        Text("· \(branch)")
                            .font(Font.custom("JetBrainsMono-Regular", size: 10.5 * scale))
                            .foregroundStyle(theme.muted)
                            .lineLimit(1)
                    }
                    if let summary = thread.lastSummary, !summary.isEmpty {
                        Text("· \(summary)")
                            .font(ui(11 * scale))
                            .foregroundStyle(theme.muted)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            if focusProtected {
                HStack(spacing: 4) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9 * scale))
                    Text("Focused")
                        .font(ui(10.5 * scale, bold: true))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.09)))
                .foregroundStyle(.secondary)
                .help("Chief is paused while you focus on this tab (+3 min cooldown)")
            }

            stateBadge(thread.state)

            Button {
                actions.onToggleAutonomy(thread)
            } label: {
                Text(thread.autonomy == .handsOff ? "Hands-off" : "Auto")
                    .font(ui(10.5 * scale, bold: true))
                    .frame(minWidth: 58 * scale)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(thread.autonomy == .handsOff ? semanticAmber.opacity(0.18) : Color.primary.opacity(0.08))
                    )
                    .foregroundStyle(thread.autonomy == .handsOff ? semanticAmber : .primary)
            }
            .buttonStyle(.plain)
            .help(thread.autonomy == .handsOff ? "Re-enable Chief autopilot on this thread" : "Pin Hands-off so Chief never touches this thread")

            HStack(spacing: 2) {
                if let tabId = thread.knifeTabId {
                    Button {
                        actions.onJumpToTab(tabId)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 12 * scale))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Jump to tab")
                } else {
                    Color.clear.frame(width: 28, height: 28)
                }

                if thread.state == .working || thread.state == .stalled {
                    Button {
                        actions.onInterruptThread(thread)
                    } label: {
                        Image(systemName: "stop.circle")
                            .font(.system(size: 12 * scale))
                            .foregroundStyle(semanticRed)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Interrupt thread and pin Hands-off")
                } else {
                    Color.clear.frame(width: 28, height: 28)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // ─── Shared Badges & Headers ───

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(ui(12 * scale, bold: true))
                .foregroundStyle(.primary)
            Text("\(count)")
                .font(ui(11 * scale).monospacedDigit())
                .foregroundStyle(theme.muted)
        }
    }

    private func runtimeBadge(_ runtime: ChiefRuntime) -> some View {
        HStack(spacing: 4) {
            Image(systemName: runtime.symbolName)
                .font(.system(size: 10 * scale))
            Text(runtime.displayName)
                .font(ui(10.5 * scale, bold: true))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
        .foregroundStyle(.primary.opacity(0.85))
    }

    private func stateBadge(_ state: ChiefThreadState) -> some View {
        let color: Color = {
            switch state {
            case .working: theme.accentColor
            case .waitingApproval, .waitingInput, .stalled: semanticAmber
            case .rateLimited: semanticRed
            case .idle, .done: .secondary
            }
        }()
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(state.label)
                .font(ui(10.5 * scale, bold: state == .waitingApproval || state == .waitingInput || state == .stalled))
                .foregroundStyle(color)
        }
        .frame(minWidth: 102 * scale, alignment: .leading)
    }

    private func decisionAccent(_ kind: ChiefDecisionKind) -> Color {
        switch kind {
        case .hardStop, .verifyFailed: semanticRed
        case .collision, .circuitBreaker, .approvalRequired, .productCall: semanticAmber
        case .readyToReview: semanticGreen
        }
    }

    private func provenanceBadge(_ kind: ChiefDecisionKind) -> some View {
        let accent = decisionAccent(kind)
        return HStack(spacing: 4) {
            Image(systemName: kind.symbolName)
                .font(.system(size: 10 * scale))
            Text(kind.badgeLabel)
                .font(ui(10.5 * scale, bold: true))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 5).fill(accent.opacity(0.16)))
        .foregroundStyle(accent)
    }
}
