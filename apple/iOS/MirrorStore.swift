import WidgetKit
import SwiftUI
import UIKit
import CloudKit
import KnifeKit
import UserNotifications

// ─── Per-session UI state for zero-loss fold continuity (iPhone Duo compact ↔ regular) ───

/// Local optimistic echo for a message just sent over CloudKit.
struct SentEcho: Identifiable, Equatable {
    let id: UUID
    let text: String
    let sent: Date
    let after: String?
    let stamp: Date

    init(text: String, after: String?, stamp: Date) {
        self.id = UUID()
        self.text = text
        self.sent = Date()
        self.after = after
        self.stamp = stamp
    }
}

/// What is being composed. Its own `@Observable` read only by the composer bar so
/// every keystroke redraws only the input bar, never the transcript above it.
@MainActor
@Observable
final class Compose {
    /// Set once the session is known: unsent drafts survive tab switches, folds, and relaunches.
    var key: String? {
        didSet {
            guard key != oldValue else { return }
            draft = key.flatMap { UserDefaults.standard.string(forKey: $0) } ?? ""
        }
    }
    var draft = "" {
        didSet {
            if let key {
                UserDefaults.standard.set(draft.isEmpty ? nil : draft, forKey: key)
            }
        }
    }
    var focused = false
    /// Picked, taken, or pasted photos waiting as thumbnails above the input until send.
    var attached: [(id: UUID, thumb: UIImage, b64: String)] = []
}

/// Survives `NavigationSplitView` compact ↔ regular reparenting when folding/unfolding iPhone Duo.
@MainActor
@Observable
final class SessionUIState {
    let compose = Compose()
    var showTerminal: Bool {
        didSet { UserDefaults.standard.set(showTerminal, forKey: "showTerminal") }
    }
    var expandedTools: Set<String> = []
    var echoes: [SentEcho] = []
    var scrollAnchorID: String?
    var isNearBottom = true
    var hasUnreadBelow = false
    var hasSettledInitialScroll = false
    var terminalLineRatio: Double = 1.0
    var askStep: [String: Int] = [:]
    var askPicked: [String: [Int: Set<Int>]] = [:]
    /// Prompt key → (tab.updatedAt when tapped, tap time). Expires after 15 s or when Mac replies with a newer screen.
    var answeredPrompts: [String: (stamp: Date, at: Date)] = [:]
    /// Earlier messages fetched from the Mac (persisted across iPhone Duo compact ↔ regular folds).
    var held: [ChatMessage] = []
    var askedEarlier: Date?

    func isPromptAnswered(_ key: String, stamp: Date) -> Bool {
        guard let hit = answeredPrompts[key] else { return false }
        return hit.stamp == stamp && hit.at.timeIntervalSinceNow > -15
    }

    func markPromptAnswered(_ key: String, stamp: Date) {
        answeredPrompts[key] = (stamp, Date())
    }

    init(recordName: String) {
        self.showTerminal = UserDefaults.standard.bool(forKey: "showTerminal")
        compose.key = "draft." + recordName
    }
}

@MainActor
final class MirrorStore: ObservableObject {
    static let shared = MirrorStore()

    @Published var tabs: [MirroredTab] = []
    @Published var openRequest: String?   // a tapped push or widget: the tab record to show
    @Published var projectLists: [String: [ProjectRef]] = [:]   // one manifest slice per Mac
    var projects: [ProjectRef] { ProjectRef.merge(Array(projectLists.values)) }
    @Published var pendingJob = false
    @Published var pendingJobText: String?
    @Published var pendingOpens: Set<String> = []   // paths we've asked the Mac to open
    @Published var iCloudAvailable = true
    @Published var hasCompletedInitialSync = false
    @Published var isSyncing = false
    @Published var lastSync: Date?
    @Published var syncError: String?               // last failure, nil once a sync succeeds
    @Published var offline = false
    @Published var pendingInputCount = 0

    private static func sortedTabs(_ list: [MirroredTab]) -> [MirroredTab] {
        list.sorted { $0.activityDate != $1.activityDate ? $0.activityDate > $1.activityDate : $0.order < $1.order }
    }

    init() {
        if DemoData.enabled {
            tabs = Self.sortedTabs(DemoData.tabs)
            projectLists = ["demo": DemoData.projects]
            lastSync = Date()
            hasCompletedInitialSync = true
        }
    }

    /// Lazy so Demo/Simulator launches never trap in `CKContainer(identifier:)` without entitlements.
    private lazy var cloud = CloudSync(role: "ios")
    private var started = false
    /// Typed, not yet accepted by iCloud. On disk, so a relaunch still sends it; `ts` goes up
    /// with every attempt, which is how the Mac knows a retry from a second input.
    private struct Outgoing: Codable { var tabId: Int; var share: SharedZone?; var text: String; var ts = Date() }
    private var pendingInputs: [Outgoing] = [] {
        didSet {
            set(\.pendingInputCount, pendingInputs.count)
            try? JSONEncoder().encode(pendingInputs).write(to: outboxURL, options: .atomic)
        }
    }
    private var outboxURL: URL { cacheURL.deletingLastPathComponent().appendingPathComponent("outbox.json") }
    // ─── Rows first: list sync skips large `chat` blobs; the viewed tab fetches whole ───
    private var staleChats: Set<String> = []
    private var viewing: String?
    private var sessionStates: [String: SessionUIState] = [:]

    func setViewing(_ id: String?) {
        viewing = id
        if let id, staleChats.contains(id) { Task { await refresh() } }
    }

    /// Ask the Mac for a longer stretch of this chat, then look for it.
    func askEarlier(_ tab: MirroredTab) {
        guard !DemoData.enabled else { return }
        Task {
            do { try await cloud.sendMore(tabId: tab.tabId) }
            catch { syncError = "Request not sent: \(error.localizedDescription)"; return }
            for _ in 0..<8 {
                try? await Task.sleep(for: .seconds(1))
                staleChats.insert(tab.id)
                await refresh()
            }
        }
    }

    func uiState(for recordName: String) -> SessionUIState {
        if let existing = sessionStates[recordName] { return existing }
        let created = SessionUIState(recordName: recordName)
        sessionStates[recordName] = created
        return created
    }

    // ─── Local cache: last mirrored state survives relaunch + works offline ───

    private struct Cache: Codable {
        var tabs: [MirroredTab]
        var projectLists: [String: [ProjectRef]]
        var lastSync: Date?
    }

    private var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("mirror.json")
    }

    @discardableResult
    private func loadCache() -> Bool {
        guard let d = try? Data(contentsOf: cacheURL),
              let c = try? JSONDecoder().decode(Cache.self, from: d) else { return false }
        tabs = Self.sortedTabs(c.tabs)
        projectLists = c.projectLists; lastSync = c.lastSync
        return true
    }

    private func saveCache() {
        let c = Cache(tabs: tabs, projectLists: projectLists, lastSync: lastSync)
        if let d = try? JSONEncoder().encode(c) { try? d.write(to: cacheURL, options: .atomic) }
    }

    func startup() async {
        guard !started else { return }
        started = true
        if DemoData.enabled {
            tabs = Self.sortedTabs(DemoData.tabs)
            projectLists = ["demo": DemoData.projects]
            lastSync = Date()
            hasCompletedInitialSync = true
            return
        }
        if !loadCache() {
            cloud.resetChangeToken()
        } else if !tabs.isEmpty {
            hasCompletedInitialSync = true
        }
        if let d = try? Data(contentsOf: outboxURL),
           let waiting = try? JSONDecoder().decode([Outgoing].self, from: d) {
            pendingInputs = waiting
        }
        CloudSync.log("startup: cached tabs=\(tabs.count)")
        await refresh()
        set(\.hasCompletedInitialSync, true)
    }

    /// User-visible "needs you" pushes, off unless asked for. The silent
    /// database subscription that keeps the mirror fresh is separate and stays on.
    static let alertsKey = "knife.pushAlerts"
    var alertsOn: Bool { UserDefaults.standard.bool(forKey: Self.alertsKey) }

    func setAlerts(_ on: Bool) {
        guard !DemoData.enabled else { return }
        Task {
            if on {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
                try? await cloud.ensureAlertSubscription()
            } else {
                try? await cloud.deleteAlertSubscription()
            }
            await syncBadge()
        }
    }

    private func syncBadge() async {
        let badge = alertsOn ? tabs.filter { $0.attention }.count : 0
        try? await UNUserNotificationCenter.current().setBadgeCount(badge)
    }

    private var subsReady = false
    private func ensureSubscriptions() async {
        guard !subsReady else { return }
        do {
            try await cloud.ensureZone()
            try await cloud.ensureDatabaseSubscription()
            if alertsOn { try await cloud.ensureAlertSubscription() }
            else { try? await cloud.deleteAlertSubscription() }
            try? await cloud.ensureSharedSubscription()
            subsReady = true
        } catch {
            CloudSync.log("ios setup failed (will retry): \(error)")
        }
    }

    /// One fetch at a time. A push during a fetch queues one more.
    private var refreshing = false, refreshQueued = false, catchingUp = false
    private var refreshBegan = Date.distantPast, generation = 0, step = ""
    func refresh() async {
        if !started { return await startup() }
        guard !DemoData.enabled else {
            lastSync = Date()
            return
        }
        if refreshing {
            guard refreshBegan.timeIntervalSinceNow < -45 else { refreshQueued = true; return }
            CloudSync.log("refresh stuck \(Int(-refreshBegan.timeIntervalSinceNow))s at \(step), starting over")
            generation += 1
        }
        let gen = generation
        refreshing = true
        set(\.isSyncing, true)
        defer {
            if gen == generation {
                refreshing = false
                set(\.isSyncing, false)
            }
        }
        repeat {
            refreshQueued = false
            refreshBegan = Date()
            await refreshOnce()
        } while gen == generation && refreshQueued && !catchingUp
        guard gen == generation else { return }
        if catchingUp { Task { await refresh() } }
    }

    /// `@Published` announces every assignment, changed or not: only real changes redraw.
    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<MirrorStore, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    private var liveQueried = Date.distantPast
    private func refreshOnce() async {
        step = "accountStatus"
        let status = try? await cloud.container.accountStatus()
        set(\.iCloudAvailable, status != .noAccount && status != .restricted)
        guard iCloudAvailable else {
            set(\.syncError, "Sign in to iCloud in Settings")
            set(\.hasCompletedInitialSync, true)
            return
        }
        step = "subscriptions"
        await ensureSubscriptions()
        step = "flushInputs"
        await flushPendingInputs()
        step = "fetchChanges"
        var delta: ZoneDelta
        do { delta = try await cloud.fetchChanges(rowsOnly: true) }
        catch {
            let isNet = (error as? CKError).map { [.networkUnavailable, .networkFailure].contains($0.code) } ?? true
            set(\.offline, isNet)
            set(\.syncError, isNet ? "Offline" : error.localizedDescription)
            catchingUp = false
            set(\.hasCompletedInitialSync, true)
            return
        }
        set(\.offline, false)
        set(\.syncError, delta.more ? "Catching up…" : nil)
        catchingUp = delta.more
        if !delta.garbage.isEmpty { Task { try? await cloud.deleteRecords(delta.garbage) } }
        // Rows-first keeps `styled` fresh (for lastActivity/dormant/UsageBar/ScreenPrompt) and skips `chat`;
        // preserve cached `chat` for non-viewed tabs and fetch the viewed tab whole.
        let held = Dictionary(tabs.map { ($0.id, $0) }) { a, _ in a }
        for i in delta.tabs.indices {
            if let h = held[delta.tabs[i].id] { delta.tabs[i].chat = h.chat }
            staleChats.insert(delta.tabs[i].id)
        }
        step = "fetchTab"
        if let id = viewing, staleChats.contains(id),
           let row = delta.tabs.first(where: { $0.id == id }) ?? held[id],
           row.share == nil {
            delta.tabs.removeAll { $0.id == id }
            if let full = try? await cloud.fetchTab(row) {
                delta.tabs.append(full)
                staleChats.remove(id)
            }
        }
        if delta.full || delta.more && liveQueried.timeIntervalSinceNow < -8 {
            liveQueried = Date()
            step = "queryLive"
            do {
                let (live, names) = try await cloud.queryLive(since: delta.full ? nil : tabs.filter { $0.share == nil }.map(\.updatedAt).max())
                delta.tabs += live.tabs
                for t in live.tabs { staleChats.remove(t.id) } // the query brings tabs whole
                delta.projects.merge(live.projects) { _, new in new }
                delta.deletedTabRecordNames = delta.deletedTabRecordNames.filter { !names.contains($0) }
                    + tabs.filter { $0.share == nil && !names.contains($0.id) }.map(\.id)
            } catch { CloudSync.log("live query failed: \(error)") }
        }
        step = "fetchShared"
        if !delta.more, let shared = try? await cloud.fetchSharedChanges() {
            delta.tabs += shared.tabs
            delta.deletedTabRecordNames += shared.deletedTabRecordNames
            delta.endedShares = shared.endedShares
        }
        if lastSync.map({ $0.timeIntervalSinceNow < -30 }) ?? true { lastSync = Date() }
        set(\.hasCompletedInitialSync, true)
        guard delta.full || !delta.tabs.isEmpty || !delta.deletedTabRecordNames.isEmpty || !delta.endedShares.isEmpty
                || !delta.projects.isEmpty || !delta.deletedProjectRecordNames.isEmpty else { return }
        var byId = Dictionary(uniqueKeysWithValues: tabs.filter { !delta.full || $0.share != nil }.map { ($0.id, $0) })
        for t in delta.tabs { byId[t.id] = t }
        for name in delta.deletedTabRecordNames { byId.removeValue(forKey: name) }
        for owner in delta.endedShares { byId = byId.filter { $0.value.share?.owner != owner } }
        tabs = Self.sortedTabs(Array(byId.values))
        staleChats.formIntersection(byId.keys)
        if delta.full { projectLists = [:] }
        for (name, refs) in delta.projects { projectLists[name] = refs }
        for name in delta.deletedProjectRecordNames { projectLists.removeValue(forKey: name) }
        pendingOpens = pendingOpens.filter { path in !tabs.contains { $0.cwd == path } }
        saveCache()
        if WidgetSnapshot(tabs: tabs).save() { WidgetCenter.shared.reloadAllTimelines() }
        step = "badge"
        await syncBadge()
    }

    /// Keystrokes go up immediately; if offline they queue on disk and flush on next refresh.
    func send(_ text: String, to tab: MirroredTab) {
        if DemoData.enabled { return }
        pendingInputs.append(Outgoing(tabId: tab.tabId, share: tab.share, text: text))
        hurry?.cancel()
        hurry = Task {
            await flushPendingInputs()
            for _ in 0..<6 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                await refresh()
            }
        }
    }
    private var hurry: Task<Void, Never>?

    private var flushing = false
    private func flushPendingInputs() async {
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }
        while let next = pendingInputs.first {
            // typed into a terminal: one that waited this long is no longer what you meant to send
            if next.ts.timeIntervalSinceNow < -600 { pendingInputs.removeFirst(); CloudSync.log("dropped an input that waited over 10 min"); continue }
            do { try await cloud.sendInput(tabId: next.tabId, share: next.share, text: next.text, ts: next.ts) }
            catch { syncError = "Unable to send message: \(error.localizedDescription)"; return }
            pendingInputs.removeFirst()
        }
    }

    /// Viewing a tab acknowledges its "waiting for you" flag immediately.
    func markSeen(_ tab: MirroredTab) {
        guard tab.attention else { return }
        if let i = tabs.firstIndex(where: { $0.id == tab.id }) { tabs[i].attention = false }
        if DemoData.enabled { return }
        Task { await syncBadge() }
        guard tab.share == nil else { return }
        Task { try? await cloud.sendSeen(tabId: tab.tabId) }
    }

    /// Close a tab on the Mac (or leave a shared session). Removed optimistically right away.
    func closeTab(_ tab: MirroredTab) {
        tabs.removeAll { $0.id == tab.id }
        sessionStates.removeValue(forKey: tab.id)
        UserDefaults.standard.removeObject(forKey: "draft." + tab.id)
        if DemoData.enabled { return }
        if let zone = tab.share {
            Task { try? await cloud.leave(zone) }
            saveCache()
            return
        }
        Task {
            try? await cloud.sendClose(tabId: tab.tabId)
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await refresh()
        }
    }

    /// Post a routed request to the Mac executor.
    func postJob(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        pendingJob = true
        pendingJobText = t
        if DemoData.enabled {
            Task {
                try? await Task.sleep(for: .milliseconds(900))
                pendingJob = false
                pendingJobText = nil
            }
            return
        }
        Task {
            do { try await cloud.sendJob(t) }
            catch {
                syncError = "Request could not be sent: \(error.localizedDescription)"
                pendingJob = false
                pendingJobText = nil
                return
            }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await refresh()
            pendingJob = false
            pendingJobText = nil
        }
    }

    /// Accept a collaborative session share invitation.
    func accept(_ metadata: CKShare.Metadata) {
        guard !DemoData.enabled else { return }
        Task {
            do { try await cloud.accept(metadata) }
            catch { syncError = "Unable to join shared session: \(error.localizedDescription)" }
            await refresh()
        }
    }

    /// Macs publishing a manifest slice — the run-on choices.
    var machines: [String] {
        projectLists.keys
            .map { String($0.dropFirst("projects-".count)) }
            .filter { $0 != ProjectRef.whereMachine && $0 != "demo" }
            .sorted()
    }

    /// Where a project's jobs run (a machine, "cloud", nil = auto executor).
    func setRunOn(_ p: ProjectRef, _ tag: String?) {
        guard let remote = p.remote else { return }
        let key = "projects-" + ProjectRef.whereMachine
        var t = ProjectRef.tags([projectLists[key] ?? []])
        t[remote] = tag
        let refs = ProjectRef.tagRefs(t)
        projectLists[key] = refs
        if DemoData.enabled { return }
        Task { try? await cloud.saveProjects(refs, machine: ProjectRef.whereMachine) }
    }

    /// Ask the Mac to open any repo folder path (matching a manifest project when known).
    func openPath(_ path: String, name: String, agent: String = "claude") {
        if let existing = projects.first(where: { $0.path == path }) {
            openProject(existing, agent: agent)
        } else {
            openProject(ProjectRef(name: name, path: path), agent: agent)
        }
    }

    /// Ask the Mac to open this project in a new tab (Antigravity, Claude Code, or Codex).
    func openProject(_ p: ProjectRef, agent: String = "claude") {
        pendingOpens.insert(p.path)
        if DemoData.enabled {
            Task {
                try? await Task.sleep(for: .milliseconds(800))
                pendingOpens.remove(p.path)
            }
            return
        }
        let encodedPath: String = switch agent {
        case "agy": "agy:" + p.path
        case "codex": "codex:" + p.path
        default: p.path
        }
        Task {
            do { try await cloud.sendOpen(path: encodedPath) }
            catch {
                syncError = "Unable to open \(p.name): \(error.localizedDescription)"
                pendingOpens.remove(p.path)
                return
            }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await refresh()
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            await refresh()
            pendingOpens.remove(p.path)
        }
    }
}
