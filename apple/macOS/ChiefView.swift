import AppKit
import Combine
import SwiftUI
import KnifeKit

/// Chief, live (⌘⇧M, the bottom bar, or a folder in the sidebar). What needs him keeps its order while the
/// pointer moves or he is writing an answer, so no card jumps away from under a click.
struct ChiefView: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject private var client = ChiefClient.shared
    @ObservedObject private var theme = AppModel.shared.theme

    /// Outlives the view: he may look at a tab before he sends.
    @MainActor private static var kept = ChiefDrafts()
    @State private var drafts = kept
    @State private var showsHistory = false
    @State private var held: [String]?
    @State private var pointer = PointerClock()
    private static let settle: TimeInterval = 2
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var titles: [Int: String] {
        Dictionary(controller.tabs.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
    }

    private var asks: [ChiefAsk] {
        let live = client.snapshot.asks(titles: titles)
        guard let held else { return live }
        let byId = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ChiefFreeze.frozen(held: held, live: live.map(\.id)).compactMap { byId[$0] }
    }

    var body: some View {
        ChiefFace(
            snapshot: client.snapshot,
            asks: asks,
            projectKey: controller.chiefProjectKey,
            projectName: controller.chiefProjectKey.map { ($0 as NSString).lastPathComponent },
            link: client.link,
            starting: client.starting,
            problem: client.problem,
            busy: client.busy,
            titles: titles,
            drafts: $drafts,
            actions: ChiefActions(
                give: { jobs, project, agent in
                    let text = drafts.job
                    drafts.job = ""
                    client.give(jobs, projectKey: project, agent: agent) { took in
                        if !took, drafts.job.isEmpty { drafts.job = text }
                    }
                },
                act: act,
                answer: { ask, text in client.answer(ask, text) },
                choose: { ask, project in client.choose(project, for: ask) },
                stop: { client.stop($0) },
                openTab: openTab,
                openURL: { NSWorkspace.shared.open($0) },
                combined: { client.combined($0, projectKey: $1) },
                setMode: { client.setMode($0) },
                setAutonomy: { client.setAutonomy($0, $1) },
                showProject: { controller.chiefProjectKey = $0 },
                start: { client.startDaemon() },
                hideProblem: { client.problem = nil },
                showHistory: { showsHistory = true }
            )
        )
        .environment(\.boardScale, theme.textScale)
        .onContinuousHover { phase in
            if case .active = phase { pointer.moved = Date() } else { pointer.moved = .distantPast }
            hold()
        }
        .onAppear {
            held = nil
            client.refresh()
        }
        .onReceive(tick) { _ in hold() }
        .onChange(of: drafts) { _, new in Self.kept = new; hold() }
        .sheet(isPresented: $showsHistory) { ChiefHistory(snapshot: client.snapshot) }
    }

    private func hold() {
        let ids = client.snapshot.asks().map(\.id)
        let writing = ids.contains { !(drafts.answers[$0] ?? "").isEmpty }
        if writing || Date().timeIntervalSince(pointer.moved) < Self.settle {
            if held == nil { held = ids }
        } else if held != nil {
            held = nil
        }
    }

    private func act(_ ask: ChiefAsk, _ act: ChiefAsk.Act) {
        switch act {
        case .openTab(let id): openTab(id)
        case .openApp(let name): NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/\(name).app"))
        case .resolve(let how): client.settle(ask, how)
        case .choose(let choice): client.answer(ask, choice)
        case .approve: client.approve(ask)
        case .decline: client.decline(ask)
        case .chooseProject: break // a menu: `choose`
        case .drop: client.drop(ask)
        case .stop: if let job = client.snapshot.goals.first(where: { $0.id == ask.goalId }) { client.stop(job) }
        }
    }

    private func openTab(_ id: Int) {
        controller.showChief = false
        controller.showBoard = false
        UserDefaults.standard.set(false, forKey: "tasksView")
        if controller.tabs.contains(where: { $0.id == id }) {
            controller.activate(id)
        } else if let thread = client.snapshot.threads.first(where: { $0.knifeTabId == id }) {
            client.focusThread(thread.id) // in another window
        }
    }
}

/// What Chief did, or while it only watches, would have done.
struct ChiefHistory: View {
    let snapshot: ChiefSnapshot
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var theme = AppModel.shared.theme

    private func when(_ d: Date) -> String {
        d.formatted(Calendar.current.isDateInToday(d) ? .dateTime.hour().minute() : .dateTime.month().day().hour().minute())
    }

    var body: some View {
        let subject = { (e: ChiefAuditEntry) -> String? in
            snapshot.goals.first { $0.id == e.goalId }?.asked ?? snapshot.threads.first { $0.id == e.threadId }?.title
        }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("History").font(ui(14, bold: true)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(snapshot.recentAudit.filter { $0.words != nil }) { e in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(e.words ?? "").font(ui(12.5))
                                if let s = subject(e) { Text(s).font(ui(12)).foregroundStyle(theme.muted).lineLimit(1) }
                            }
                            Spacer(minLength: 0)
                            Text(when(Date(timeIntervalSince1970: e.ts / 1000)))
                                .font(ui(11.5)).foregroundStyle(theme.muted)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 560, height: 420)
    }
}
