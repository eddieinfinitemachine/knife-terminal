import AppKit
import SwiftUI
import KnifeKit

/// Live Chief Manager view inside Knife Terminal (⌘⇧M / footer `chief`).
/// Uses ChiefFreeze + PointerClock so Needs You cards never jump under a moving pointer or active draft.
struct ChiefView: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject private var client = ChiefClient.shared
    @ObservedObject private var theme = AppModel.shared.theme

    @State private var goalPrompt = ""
    @State private var goalRepo = ""
    @State private var goalRuntime = "auto"
    @State private var runtimeFilter = "all"
    @State private var replyDrafts: [String: String] = [:]
    @State private var editingDecisionId: String?
    @State private var showAudit = false

    @State private var heldDecisionIds: [String]?
    @State private var pointer = PointerClock()
    private static let settle: TimeInterval = 2
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var liveDecisionIds: [String] {
        client.snapshot.decisions.map(\.id)
    }

    private var shownDecisionIds: [String] {
        if let held = heldDecisionIds {
            return ChiefFreeze.frozen(held: held, live: liveDecisionIds)
        }
        return liveDecisionIds
    }

    private var knownRepos: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for tab in controller.tabs {
            if let cwd = tab.currentCwd ?? tab.opts.cwd, !seen.contains(cwd) {
                seen.insert(cwd)
                out.append(cwd)
            }
        }
        for t in client.snapshot.threads {
            if let p = t.repoPath, !seen.contains(p) {
                seen.insert(p)
                out.append(p)
            }
        }
        return out
    }

    var body: some View {
        ChiefContentFace(
            snapshot: client.snapshot,
            selectedProjectKey: controller.chiefProjectKey,
            connected: client.connected,
            starting: client.starting,
            errorMessage: client.lastError,
            orderedDecisionIds: shownDecisionIds,
            knownRepos: knownRepos,
            goalPrompt: $goalPrompt,
            goalRepo: $goalRepo,
            goalRuntime: $goalRuntime,
            runtimeFilter: $runtimeFilter,
            replyDrafts: $replyDrafts,
            editingDecisionId: $editingDecisionId,
            actions: ChiefActions(
                onToggleMode: { client.setMode($0) },
                onStartDaemon: { client.startDaemon() },
                onSelectProject: { controller.chiefProjectKey = $0 },
                onDispatchGoal: { prompt, projKey, repo, rt in
                    client.createGoal(prompt: prompt, projectKey: projKey, repoPath: repo, preferredRuntime: rt)
                },
                onDispatchGoalBatch: { prompts, projKey, repo, rt in
                    client.createGoalBatch(prompts: prompts, projectKey: projKey, repoPath: repo, preferredRuntime: rt)
                },
                onApproveDecision: { dec in
                    client.resolveDecision(dec.id, resolution: "approve")
                },
                onEditDecision: { dec, reply in
                    client.resolveDecision(dec.id, resolution: "edit", replyText: reply)
                },
                onTakeOverDecision: { dec in
                    client.resolveDecision(dec.id, resolution: "take_over")
                    if let tabId = client.snapshot.threads.first(where: { $0.id == dec.threadId })?.knifeTabId {
                        jumpToTab(tabId)
                    }
                },
                onOpenWorktreeDecision: { dec in
                    client.resolveDecision(dec.id, resolution: "open_worktree")
                },
                onRetryVerifyDecision: { dec in
                    client.resolveDecision(dec.id, resolution: "retry_verify")
                },
                onDismissDecision: { dec in
                    client.resolveDecision(dec.id, resolution: "dismissed")
                },
                onCreateCombinedPr: { client.createCombinedPr(projectKey: $0) },
                onOpenIntegration: { client.openProjectIntegration(projectKey: $0) },
                onSyncIntegration: { client.syncProjectIntegration(projectKey: $0) },
                onResetIntegration: { client.resetProjectIntegration(projectKey: $0) },
                onJumpToTab: { jumpToTab($0) },
                onOpenExternalApp: { appName in
                    NSWorkspace.shared.launchApplication(appName)
                },
                onOpenURL: { url in
                    NSWorkspace.shared.open(url)
                },
                onToggleAutonomy: { thread in
                    client.setAutonomy(
                        threadId: thread.id,
                        autonomy: thread.autonomy == .handsOff ? .auto : .handsOff
                    )
                },
                onInterruptThread: { thread in
                    client.interruptThread(thread.id)
                },
                onOpenAudit: { showAudit = true }
            )
        )
        .environment(\.boardScale, theme.textScale)
        .onContinuousHover { phase in
            if case .active = phase { pointer.moved = Date() } else { pointer.moved = .distantPast }
            settleHold()
        }
        .onAppear {
            heldDecisionIds = nil
            client.refresh()
        }
        .onReceive(tick) { _ in settleHold() }
        .onChange(of: editingDecisionId) { _, _ in settleHold() }
        .sheet(isPresented: $showAudit) {
            ChiefAuditSheet(entries: client.snapshot.recentAudit)
        }
    }

    private func settleHold() {
        let shouldHold = editingDecisionId != nil || Date().timeIntervalSince(pointer.moved) < Self.settle
        if shouldHold {
            if heldDecisionIds == nil { heldDecisionIds = liveDecisionIds }
        } else {
            heldDecisionIds = nil
        }
    }

    private func jumpToTab(_ tabId: Int) {
        controller.showChief = false
        controller.showBoard = false
        UserDefaults.standard.set(false, forKey: "tasksView")
        if controller.tabs.contains(where: { $0.id == tabId }) {
            controller.activate(tabId)
        } else {
            client.focusThread(
                client.snapshot.threads.first(where: { $0.knifeTabId == tabId })?.id ?? ""
            )
        }
    }
}

private struct ChiefAuditSheet: View {
    let entries: [ChiefAuditEntry]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Chief Audit Trail")
                    .font(ui(14, bold: true))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Divider()
            if entries.isEmpty {
                Text("No actions logged yet.")
                    .font(ui(12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 8) {
                                    Text(entry.action)
                                        .font(ui(11.5, bold: true))
                                    Text("\(entry.mode.rawValue) · \(entry.outcome)")
                                        .font(ui(10.5))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(Date(timeIntervalSince1970: entry.ts / 1000).formatted(date: .omitted, time: .standard))
                                        .font(ui(10.5).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Text(entry.reason)
                                    .font(ui(11.5))
                                    .foregroundStyle(.primary.opacity(0.9))
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 560, height: 420)
    }
}
