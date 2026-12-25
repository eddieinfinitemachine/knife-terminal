import Foundation
import KnifeKit
import Network
import Observation
import OSLog
import UIKit
import UserNotifications

/// Everything the screens show and every action they take. State changes here first and at once; iCloud follows from
/// the outbox. One instance, shared with the App Intents and the push handler.
@MainActor
@Observable
final class ChiefStore {
    private(set) var state: SavedState
    private(set) var phone = TalkStatus.Phone()
    private(set) var now: Date
    let talk: Talk

    // ─── Where he is ───
    /// nil: Home.
    private(set) var openThread: String?
    var showsThreads = false
    var showsSettings = false
    /// The thread his last words from Home went to, shown there until he moves on.
    private(set) var justSent: String?
    /// The last thread he archived, to undo.
    private(set) var justArchived: String?
    /// The recording being turned into words again.
    private(set) var retrying: Target?
    /// What stopped an approval, shown on its card.
    private(set) var approvalProblem: [String: String] = [:]
    /// Where each thread was scrolled to, so folding the phone or coming back lands on the same message.
    @ObservationIgnored var scrollAnchor: [String: String] = [:]

    /// The undo window.
    nonisolated static let undoWindow: TimeInterval = 5

    @ObservationIgnored let gate: ApprovalGate
    @ObservationIgnored let alerts: Alerts
    @ObservationIgnored private let cloud: any ChiefCloudStore
    @ObservationIgnored private let disk: Disk
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let hold: TimeInterval
    @ObservationIgnored private var flushing = false
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var prepared = false
    @ObservationIgnored private var due: Task<Void, Never>?
    @ObservationIgnored private var network: NWPathMonitor?
    @ObservationIgnored private var startWhenActive = false

    private static let log = Logger(subsystem: "com.zelig.chief", category: "store")

    init(cloud: any ChiefCloudStore, disk: Disk, capture: VoiceCapture, gate: ApprovalGate, alerts: Alerts,
         hold: TimeInterval = ChiefStore.undoWindow, clock: @escaping () -> Date = Date.init) {
        self.cloud = cloud; self.disk = disk; self.gate = gate; self.alerts = alerts; self.hold = hold; self.clock = clock
        disk.prepare()
        var s = disk.load()
        now = clock()
        if let cut = s.recording { // the app was closed in the middle of it
            if FileManager.default.fileExists(atPath: disk.audio(cut.audio).path) {
                var d = s.drafts[cut.target.key] ?? Draft()
                d.audio.append(cut.audio)
                if d.text.isEmpty || d.reason == .typed { d.reason = .recovered }
                s.drafts[cut.target.key] = d
            }
            s.recording = nil
        }
        state = s
        talk = Talk(capture: capture, disk: disk, clock: clock)
        talk.onOpen = { [weak self] r in self?.change { $0.recording = r } }
        talk.onTake = { [weak self] t in self?.take(t) }
        alerts.subscribe = { [weak self] on in try await self?.subscribe(on) }
        talk.vocabulary = { [weak self] in Words.vocabulary(self?.state.machines.values.sorted { $0.id < $1.id } ?? []) }
        disk.removeAudio(notIn: s.audioInUse)
        disk.save(s)
        scheduleHeld()
    }

    // ─── State ───

    private func change(_ f: (inout SavedState) -> Void) {
        let before = state.audioInUse
        f(&state)
        now = clock()
        if !disk.save(state) { Self.log.error("could not save") }
        if state.audioInUse != before { disk.removeAudio(notIn: state.audioInUse) }
        alerts.setBadge(needsYou.count)
    }

    var openTarget: Target { openThread.map(Target.thread) ?? .new }
    func thread(_ id: String) -> TalkThread? { state.threads[id] }
    func status(_ t: TalkThread) -> TalkStatus { TalkStatus.of(t, in: state, phone: phone, now: now) }

    struct Row: Identifiable, Equatable {
        var thread: TalkThread
        var status: TalkStatus
        var lastLine: String
        var id: String { thread.id }
    }

    func rows(archived: Bool = false) -> [Row] {
        state.threads.values.filter { state.isArchived($0) == archived }.map { t in
            Row(thread: t, status: status(t), lastLine: Transcript.lastLine(state.messages(in: t.id), thread: t))
        }.sorted { a, b in
            a.status.section != b.status.section ? a.status.section.rawValue < b.status.section.rawValue
                : (lastMoment(a.thread), a.id) > (lastMoment(b.thread), b.id)
        }
    }

    func lastMoment(_ t: TalkThread) -> Date {
        max(t.updatedAt, state.messages.values.filter { $0.threadId == t.id && $0.role == .you }.map(\.createdAt).max() ?? .distantPast)
    }

    var needsYou: [TalkThread] {
        state.threads.values.filter { !state.isArchived($0) && status($0).needsYou }.sorted { $0.updatedAt > $1.updatedAt }
    }

    // ─── Going places ───

    func open(thread id: String) {
        guard state.threads[id] != nil else { return }
        if justSent != id { justSent = nil }
        openThread = id
        showsThreads = false; showsSettings = false; justArchived = nil
        talk.problem = nil
        Task { await alerts.clear(threadId: id) }
    }

    func goHome() {
        openThread = nil; justSent = nil; showsThreads = false; justArchived = nil; talk.problem = nil
    }

    func openThreads() { showsThreads = true }
    func closeThreads() { showsThreads = false; justArchived = nil }

    // ─── Talking ───

    func startTalking() {
        guard !talk.isActive else { return }
        if openThread == nil { justSent = nil }
        let target = openTarget
        Task { await talk.start(target) }
    }
    func finishTalking() { Task { await talk.finish() } }

    /// The Action button: opens the app recording, and ends the recording when pressed again.
    func talkFromIntent() {
        if talk.isActive { finishTalking(); return }
        goHome(); showsSettings = false
        if UIApplication.shared.applicationState == .active { startTalking() } else { startWhenActive = true }
    }

    private func take(_ t: Take) {
        let draft = state.drafts[t.target.key]
        if let text = t.text, t.ending == .finished, draft == nil {
            send(text, to: t.target, audio: [t.audio])
            return
        }
        // Words he is still working on, or a recording that ended by itself: kept for him to send.
        change { s in
            var d = draft ?? Draft()
            d.text = [d.text, t.text ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            d.audio.append(t.audio)
            if t.text == nil { d.reason = .noWords } else if draft == nil {
                switch t.ending {
                case .finished: d.reason = .typed
                case .interrupted: d.reason = .interrupted
                case .background: d.reason = .background
                case .silence: d.reason = .silence
                }
            }
            s.drafts[t.target.key] = d
        }
    }

    func draft(_ target: Target) -> Draft? { state.drafts[target.key] }
    /// Only words that are still a draft: a field on its way out writes once more after its words have gone.
    func edit(_ target: Target, text: String) {
        guard draft(target) != nil else { return }
        change { $0.drafts[target.key]?.text = text }
    }
    func startTyping(_ target: Target) { if draft(target) == nil { change { $0.drafts[target.key] = Draft() } }; talk.problem = nil }
    func deleteDraft(_ target: Target) { change { $0.drafts[target.key] = nil } }

    func sendDraft(_ target: Target) {
        guard let d = draft(target) else { return }
        let text = d.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        change { $0.drafts[target.key] = nil; $0.say(text, to: target, audio: d.audio, now: clock(), hold: hold) }
        sent(target)
    }

    /// Turns a kept recording into words again.
    func retryWords(_ target: Target) async {
        guard let d = draft(target), !d.audio.isEmpty, retrying == nil else { return }
        retrying = target
        defer { retrying = nil }
        var words: [String] = []
        for name in d.audio { if let w = await talk.transcribe(name) { words.append(w) } }
        guard !words.isEmpty, draft(target) != nil else { return }
        change { s in
            s.drafts[target.key]?.text = words.joined(separator: " ")
            if s.drafts[target.key]?.reason == .noWords { s.drafts[target.key]?.reason = .typed }
        }
    }

    // ─── Sending ───

    func send(_ text: String, to target: Target, audio: [String] = [], hold: TimeInterval? = nil) {
        change { $0.say(text, to: target, audio: audio, now: clock(), hold: hold ?? self.hold) }
        sent(target)
    }

    private func sent(_ target: Target) {
        if target == .new, openThread == nil {
            justSent = state.outbox.last(where: \.isMessage).flatMap { state.messages[$0.id]?.threadId }
        }
        scheduleHeld()
    }

    private func post(_ m: TalkMessage, hold: TimeInterval = 0) {
        change { $0.post(m, hold: hold, now: clock()) }
        scheduleHeld()
    }

    /// Words come back to be fixed; a tapped answer just goes back to being unanswered.
    func undo(threadId: String) {
        guard let item = state.pendingMessage(in: threadId) else { return }
        change { s in
            guard let back = s.undo(item.id, now: clock()), back.message.payload.choice == nil, back.message.payload.approved == nil else { return }
            s.drafts[back.target.key] = Draft(text: back.message.text, audio: back.audio, reason: .undone)
        }
        if justSent == threadId { justSent = nil }
        if openThread == threadId, state.threads[threadId] == nil { openThread = nil }
    }

    /// For the App Intent: no undo window, and it waits for the save so the app may be suspended right after.
    func sendNow(_ text: String) async -> Bool {
        change { $0.say(text, to: .new, now: clock(), hold: 0) }
        let id = state.outbox.last?.id
        await flush()
        return !state.outbox.contains { $0.id == id }
    }

    func choose(_ choice: String, for m: TalkMessage) { post(Approval.choose(choice, for: m, now: clock()), hold: hold) }
    func decline(_ m: TalkMessage) { approvalProblem[m.id] = nil; post(Approval.decline(m, now: clock()), hold: hold) }

    /// Only after Face ID or the passcode, and only if the request is still the open one, word for word.
    func approve(_ asked: TalkMessage) async {
        approvalProblem[asked.id] = nil
        guard Approval.exact(asked) != nil else {
            approvalProblem[asked.id] = "The exact text didn’t arrive, so this can’t be approved. Ask Chief to send it again."
            return
        }
        guard gate.isSetUp else {
            approvalProblem[asked.id] = "Set up Face ID or a passcode in Settings to approve this."
            return
        }
        guard let proof = await Approval.authenticate(asked, gate: gate) else { return } // he cancelled: nothing changes
        guard let thread = state.threads[asked.threadId], let current = state.messages[asked.id],
              Transcript.openAsk(state.messages(in: thread.id), thread: thread)?.id == asked.id,
              let answer = Approval.approve(current, proof: proof, now: clock()) else {
            approvalProblem[asked.id] = "This changed while you were approving it. Read it again."
            return
        }
        post(answer)
    }

    func stop(_ t: TalkThread) {
        var p = TalkPayload(); p.command = "stop"
        post(TalkMessage(threadId: t.id, role: .you, kind: .command, text: "You stopped this", payload: p, createdAt: clock()))
    }

    func retarget(_ t: TalkThread, project: TalkProject?, runtime: String?) {
        guard project != nil || runtime != nil else { return }
        var p = TalkPayload(); p.command = "retarget"; p.projectPath = project?.path; p.runtime = runtime
        let to = [project?.name, Words.runtime(runtime)].compactMap { $0 }.joined(separator: " and ")
        post(TalkMessage(threadId: t.id, role: .you, kind: .command, text: "You switched this to \(to)", payload: p, createdAt: clock()))
    }

    /// The last thing he asked for in this thread, again.
    func tryAgain(_ t: TalkThread) {
        guard let last = state.messages(in: t.id).last(where: { $0.role == .you && $0.kind == .request }) else { return }
        send(last.text, to: .thread(t.id))
    }

    func archive(_ t: TalkThread, _ archived: Bool = true) {
        change { s in
            s.threads[t.id]?.archived = archived
            s.archivedAt[t.id] = archived ? clock() : nil
            s.outbox.removeAll { $0.work == .archive(threadId: t.id) }
            s.outbox.append(OutboxItem(id: "archive-" + t.id, work: .archive(threadId: t.id)))
        }
        justArchived = archived ? t.id : nil
        if archived, openThread == t.id { openThread = nil }
        scheduleHeld()
    }

    // ─── iCloud ───

    /// Sends what is due now and wakes up again when the next undo window closes.
    private func scheduleHeld() {
        due?.cancel()
        guard !state.outbox.isEmpty else { return }
        let next = state.outbox.map { $0.holdUntil ?? .distantPast }.min() ?? .distantPast
        due = Task { [weak self] in
            guard let self else { return }
            let wait = next.timeIntervalSince(self.clock())
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
            Task { // its own task: the next request cancels this timer, and must not cancel a save under way
                await self.flush()
                if self.state.outbox.contains(where: { $0.isHeld(self.clock()) }) { self.scheduleHeld() }
            }
        }
    }

    /// Saves everything whose undo window has closed, oldest first. Stops at the first failure and keeps the rest, in
    /// order; the next refresh, network change or launch goes on from there. Saving a record twice is harmless.
    func flush() async {
        while flushing { // wait for the one under way: whoever asked may be about to be suspended
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(30))
        }
        flushing = true
        defer { flushing = false }
        while let item = state.outbox.first(where: { !$0.isHeld(clock()) }) {
            guard phone.online, await signedIn() else { return }
            do {
                try await send(item)
                if phone.trouble { phone.trouble = false }
            } catch {
                Self.log.error("not saved: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
                phone.trouble = true
                return
            }
        }
    }

    private func send(_ item: OutboxItem) async throws {
        if !prepared { try await cloud.prepare(); prepared = true }
        switch item.work {
        case .message(let isNew):
            guard var m = state.messages[item.id] else { return drop(item) }
            // The backup Mac waits 60 s from `createdAt` before it may take a request. One that sat here offline
            // counts from when it is really sent, or the MacBook would never get its turn.
            let sentAt = clock()
            if sentAt.timeIntervalSince(m.createdAt) > 15 { m.createdAt = sentAt; change { $0.messages[m.id]?.createdAt = sentAt } }
            if isNew, !item.threadSaved, let t = state.threads[m.threadId] {
                try await cloud.save(thread: t)
                change { s in if let i = s.outbox.firstIndex(where: { $0.id == item.id }) { s.outbox[i].threadSaved = true } }
            }
            try await cloud.save(message: m)
            drop(item)
            if m.kind == .request, !talk.isActive { Task { await alerts.askOnce() } }
        case .archive(let id):
            await refresh() // the Mac may have written it since
            if let t = state.threads[id] { try await cloud.save(thread: t) }
            drop(item)
        }
    }

    private func drop(_ item: OutboxItem) { change { $0.outbox.removeAll { $0.id == item.id } } }

    private func signedIn() async -> Bool {
        let yes = await cloud.accountAvailable()
        if phone.signedIn != yes { phone.signedIn = yes }
        return yes
    }

    /// Fetches what changed. The place in the change feed moves on only after it is on disk.
    @discardableResult
    func refresh() async -> Bool {
        guard !refreshing else { return false }
        refreshing = true
        defer { refreshing = false }
        now = clock()
        guard phone.online, await signedIn() else { return false }
        do {
            if !prepared { try await cloud.prepare(); prepared = true }
            var all = ChiefChanges(threads: [], messages: [], machines: [], deletedThreadIds: [], full: false, more: false)
            while true {
                let page = try await cloud.changes()
                all.threads += page.threads; all.messages += page.messages.map(disk.keepImage); all.machines += page.machines
                all.deletedThreadIds += page.deletedThreadIds; all.full = all.full || page.full
                // a whole-zone fetch in pages is applied in one go, so nothing blinks out in between
                if !page.more || !all.full { apply(all); all.threads = []; all.messages = []; all.machines = []; all.deletedThreadIds = [] }
                await cloud.commit(page)
                if !page.more { break }
            }
            return true
        } catch {
            Self.log.error("not fetched: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
            return false
        }
    }

    private func apply(_ c: ChiefChanges) {
        guard c.full || !(c.threads.isEmpty && c.messages.isEmpty && c.machines.isEmpty && c.deletedThreadIds.isEmpty) else { return }
        change { $0.merge(c) }
        if let id = openThread, state.threads[id] == nil { openThread = nil }
        if let id = openThread, !c.messages.isEmpty { Task { await alerts.clear(threadId: id) } }
    }

    // ─── Life of the app ───

    func watchNetwork() {
        guard network == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.setOnline(online) }
        }
        m.start(queue: .main)
        network = m
    }

    func setOnline(_ online: Bool) {
        guard phone.online != online else { return }
        phone.online = online
        if online { Task { await flush(); await refresh() } }
    }

    /// While the app is in front: send, fetch, keep the clock moving. Pushes are best effort, so this also asks.
    func runWhileActive() async {
        if startWhenActive { startWhenActive = false; startTalking() }
        await alerts.refreshPermission()
        while !Task.isCancelled {
            // its own task, so leaving the app doesn't cut a save short
            await Task { await flush(); await refresh() }.value
            now = clock()
            let busy = rows().contains { $0.status.section != .earlier }
            try? await Task.sleep(for: .seconds(busy ? 3 : 10))
        }
    }

    /// He put the phone away: a recording is finished and kept, and what was waiting on Undo goes out now.
    func leave() async {
        let app = UIApplication.shared
        var token = UIBackgroundTaskIdentifier.invalid
        token = app.beginBackgroundTask { app.endBackgroundTask(token); token = .invalid }
        if talk.phase == .listening || talk.phase == .starting { await talk.finish(.background) }
        releaseHeld()
        await flush()
        if token != .invalid { app.endBackgroundTask(token) }
    }

    func releaseHeld() {
        guard state.outbox.contains(where: { $0.holdUntil != nil }) else { return }
        change { s in for i in s.outbox.indices { s.outbox[i].holdUntil = nil } }
    }

    func openFromAlert(_ id: String?) async {
        if let id, state.threads[id] != nil { open(thread: id) }
        await refresh()
        if let id { open(thread: id) } else if let first = needsYou.first { open(thread: first.id) } // an alert that doesn't say which
    }

    func presentation(forThread id: String?) -> UNNotificationPresentationOptions {
        let looking = id != nil && id == openThread && !showsThreads && !showsSettings
        return looking || !alerts.isOn ? [] : [.banner, .list]
    }

    /// Words typed on a notification. They answer an open question; on an approval they are only ever words.
    func reply(_ text: String, threadId: String) async {
        await refresh()
        guard state.threads[threadId] != nil else { return }
        change { $0.say(text, to: .thread(threadId), now: clock(), hold: 0) }
        await flush()
    }

    private func subscribe(_ on: Bool) async throws {
        if !prepared { try await cloud.prepare(); prepared = true }
        try await cloud.setPushAlerts(on)
    }
}
