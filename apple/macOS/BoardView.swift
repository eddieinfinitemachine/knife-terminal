import SwiftUI
import AppKit
import KnifeKit

// ─── Session board: every live agent session on one screen ───
// One card per tab that has claude/codex running (not agy: its transcript isn't read), grouped by
// whose move it is: waiting on you, working, finished. A card leads with where the work is (a model's
// recap, RecapStore) and the one next step, and has a reply field that types into its tab. Made for
// clearing a queue of "needs input" without visiting each tab. The cards themselves are drawn by
// BoardFaces.swift from plain values; this file feeds them the live tabs.

struct BoardCardData: Identifiable {
    let tabId: Int
    let agent: String           // "claude" | "codex"
    let messages: [ChatMessage] // the excerpt shown on the card
    let transcript: String?     // its file: the recap's key
    let recent: [ChatMessage]   // the last 40 messages, what a recap is written from
    let updated: Date?          // the transcript's last write
    let lastAgent: String?      // the agent's last message
    let lastTool: ChatMessage?  // the last tool call, wherever it is
    let endsOnTool: ChatMessage? // the transcript's last message, when it's a tool call (a permission prompt's)
    var lastId: String? { recent.last?.id }
    var id: Int { tabId }
}

/// When the pointer last moved over the board or Chief view. A reference, not a @State value: it
/// changes on every mouse move and mustn't redraw the view.
final class PointerClock { var moved = Date.distantPast }

struct BoardView: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var theme = AppModel.shared.theme
    @ObservedObject var recaps = RecapStore.shared
    @State private var cards: [BoardCardData] = []
    @State private var agyHidden = 0
    @State private var loaded = false
    @State private var refreshing = false
    // Per card, by tab id, here and not in the card: a card that changes section is a new view.
    @State private var drafts: [Int: String] = [:]
    @State private var expanded: [Int: Bool] = [:]
    @FocusState private var focus: Int?
    // Holding still (lessons: live-regrouping lists): while the pointer is on the move over the board
    // (someone aiming at a card) or a reply is half-written, cards keep the section and place they had
    // when that began; `held` is that arrangement. Not "while the pointer is over the board", the
    // sidebar's rule: the board fills the window, so the pointer is nearly always over it and a card
    // whose recap came back with an ask would sit under "finished" until the pointer left.
    @State private var held: BoardLayout.Arrangement?
    @State private var pointer = PointerClock()
    private static let settle: TimeInterval = 2   // a pointer at rest this long lets the board catch up
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        let entries = self.entries
        let live = Self.arrangement(entries, recaps)
        let shown = held.map { BoardLayout.frozen($0, live: live) } ?? live
        let byId = Dictionary(entries.map { ($0.1.id, $0) }, uniquingKeysWith: { a, _ in a })
        Group {
            if !loaded {
                Text("reading sessions…").font(ui(12)).foregroundStyle(theme.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                VStack(spacing: 6) {
                    Text("no live agent sessions").font(ui(12)).foregroundStyle(theme.muted)
                    Text("open a project from the sidebar").font(ui(11)).foregroundStyle(theme.muted)
                    if agyHidden > 0 {
                        Text("\(agyHidden) agy \(agyHidden == 1 ? "tab isn't" : "tabs aren't") shown: agy's transcript isn't read yet")
                            .font(ui(11)).foregroundStyle(theme.muted)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    BoardContent(shown: shown, counts: live.mapValues(\.count), agyHidden: agyHidden,
                                 moved: BoardLayout.moved(shown: shown, live: live), resort: resort) { id in
                        if let e = byId[id] { liveCard(e.0, e.1, shownIn: shown.first { $0.value.contains(id) }?.key ?? .finished) }
                    }
                }
                .onContinuousHover { phase in
                    if case .active = phase { pointer.moved = Date() } else { pointer.moved = .distantPast }
                    settleHold()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: theme.nsColor(theme.current.background)))
        .environment(\.boardScale, theme.textScale)
        .onAppear { held = nil; refresh() }
        // the tick is also what lets go: the first one after the pointer has been at rest for `settle`
        .onReceive(tick) { _ in settleHold(); refresh() }
        .onChange(of: drafts) { _, _ in settleHold() }
        // Away from the window: show where things are now (a half-written reply holds again at the next tick).
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { n in
            if n.object as? NSWindow === controller.window { pointer.moved = .distantPast; held = nil }
        }
    }

    private func liveCard(_ card: BoardCardData, _ tab: TabModel, shownIn: BoardSection) -> some View {
        let id = tab.id
        return LiveSessionCard(tab: tab, data: card, shownIn: shownIn, expanded: expanded[id],
                               draft: Binding(get: { drafts[id] ?? "" }, set: { drafts[id] = $0 }),
                               focus: $focus,
                               setExpanded: { expanded[id] = $0 },
                               open: { controller.activate(id); controller.showBoard = false })
    }

    // ─── Holding still ───

    private var holding: Bool {
        -pointer.moved.timeIntervalSinceNow < Self.settle
            || drafts.values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Start holding the arrangement as it is now, or let go of it. Writes `held` only when that changes,
    /// so the mouse moves that call this don't redraw anything.
    private func settleHold() {
        if holding { if held == nil { held = Self.arrangement(entries, recaps) } } else if held != nil { held = nil }
    }

    /// re-sort: take the live arrangement, and keep holding that one while the pointer's still moving.
    private func resort() { held = holding ? Self.arrangement(entries, recaps) : nil }

    // ─── Live state ───

    /// Cards whose tab is still open, in the tabs' order (the sidebar's manual order).
    private var entries: [(BoardCardData, TabModel)] {
        let byId = Dictionary(controller.tabs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return cards.compactMap { c in byId[c.tabId].map { (c, $0) } }
    }

    private static func arrangement(_ entries: [(BoardCardData, TabModel)], _ recaps: RecapStore) -> BoardLayout.Arrangement {
        BoardLayout.arrange(entries.map { c, tab in
            let item = item(tab, c, recaps)
            return BoardLayout.Card(id: item.id, section: item.section, unread: item.unread)
        })
    }

    /// A tab and what was read of its transcript → what its card shows.
    static func item(_ tab: TabModel, _ c: BoardCardData, _ recaps: RecapStore) -> BoardItem {
        let recap = c.transcript.flatMap { recaps.recaps[$0] }
        let current = recap != nil && recap?.lastId == c.lastId
        let working = tab.working && !tab.attention
        let needsInput = tab.status == .needsInput
        var ask = BoardLayout.currentAsk(waiting: recap?.waiting, current: current, working: working)
        if needsInput, ask == nil { ask = "answer the prompt in its tab" }
        let pending = c.transcript.map(recaps.pending.contains) ?? false
        let failed = c.transcript.map { recaps.failed[$0] != nil } ?? false
        let state: BoardItem.RecapState =
            pending ? .writing
            : recap == nil ? (failed ? .failed : .none)
            : current ? .current
            : failed ? .failed : .stale
        let bg = tab.background
        let bgCount = bg.agents + bg.commands.count
        return BoardItem(
            id: tab.id, emoji: tab.emoji, folder: tab.opts.cwd, title: tab.title, context: tab.context, agent: c.agent,
            section: BoardSection.of(needsInput: needsInput, ask: ask != nil, working: working),
            working: working, attention: tab.attention, unread: tab.status == .ready,
            background: bgCount > 0 ? "\(bgCount) in background" : nil, backgroundHelp: TabDot.backgroundHelp(bg),
            recap: recap?.recap, ask: ask, next: recap?.next, recapState: state, recapAt: recap?.at,
            updated: c.updated, lastAgent: c.lastAgent, pendingTool: needsInput ? c.endsOnTool : nil,
            // a transcript with nothing in it yet has nothing to summarise: "no transcript yet", not "summarising…"
            lastTool: c.lastTool?.text, excerpt: c.messages, hasTranscript: c.transcript != nil && !c.recent.isEmpty)
    }

    private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        // Snapshot on the main actor; the pid lookups and transcript reads happen
        // off it. The shell's real cwd is the one that matters: a tab opened with
        // ⌘T has no launch cwd at all, and `cd`-ing doesn't change the one it was
        // opened with, so both would leave the card blank.
        let snap = controller.tabs.map {
            (id: $0.id, pid: $0.shellPid, fallback: $0.lastReportedCwd ?? $0.opts.cwd,
             source: TranscriptReader.source(for: $0, cwd: nil))
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let byShell = TabModel.agentsByShell(Set(snap.map(\.pid).filter { $0 > 0 }))
            let agy = snap.filter { $0.pid > 0 && byShell[$0.pid] == "agy" }.count
            let fresh = snap.compactMap { t -> BoardCardData? in
                guard t.pid > 0, let agent = byShell[t.pid], agent != "agy" else { return nil }
                let cwd = TabModel.cwdOf(pid: t.pid) ?? t.fallback
                var src = t.source; src.cwd = cwd
                let read = TranscriptReader.transcript(src)
                let all = read?.msgs ?? []
                let updated = read.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }
                return BoardCardData(tabId: t.id, agent: agent, messages: Self.excerpt(all),
                                     transcript: read?.path, recent: Array(all.suffix(40)), updated: updated,
                                     lastAgent: all.last { $0.kind == .assistant }?.text,
                                     lastTool: all.last { $0.kind == .tool },
                                     endsOnTool: all.last.flatMap { $0.kind == .tool ? $0 : nil })
            }
            DispatchQueue.main.async {
                cards = fresh
                agyHidden = agy
                loaded = true
                refreshing = false
                askForRecaps()
            }
        }
    }

    /// Each card's recap is (re)written when stale; the store skips the ones it has or is writing.
    private func askForRecaps() {
        for (c, tab) in entries {
            guard let key = c.transcript else { continue }
            recaps.want(key: key, messages: c.recent, status: RecapStore.status(tab.status),
                        working: tab.working && !tab.attention)
        }
    }

    /// The last thing you said and everything since, capped so cards stay short.
    static func excerpt(_ msgs: [ChatMessage]) -> [ChatMessage] {
        let fromUser = msgs.lastIndex { $0.kind == .user }.map { Array(msgs[$0...]) } ?? msgs
        return Array(fromUser.suffix(6))
    }
}

/// Watches one tab so its card's state words, dot and placeholder follow it between refreshes;
/// the card's place on the board is BoardView's to decide.
private struct LiveSessionCard: View {
    @ObservedObject var tab: TabModel
    @ObservedObject var recaps = RecapStore.shared
    let data: BoardCardData
    let shownIn: BoardSection
    let expanded: Bool?
    @Binding var draft: String
    var focus: FocusState<Int?>.Binding
    let setExpanded: (Bool) -> Void
    let open: () -> Void

    var body: some View {
        let item = BoardView.item(tab, data, recaps)
        let exchange = item.exchange(expanded: expanded, shownIn: shownIn)
        SessionCardFace(item: item, exchange: exchange, draft: $draft, focus: focus,
                        open: open, send: send,
                        toggle: { setExpanded(exchange == .hidden) },
                        rewrite: rewrite)
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Text and Enter in one chunk reads as a paste to TUIs; send the CR later (same as phone input).
        let view = tab.view
        tab.whenAgentUp {
            view.send(txt: text)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { view.send(txt: "\r") }
        }
        draft = ""
    }

    private func rewrite() {
        guard let key = data.transcript else { return }
        recaps.rewrite(key: key, messages: data.recent, status: RecapStore.status(tab.status))
    }
}
