import Foundation

// ─── Pure domain models & layout/policy helpers for Chief (multi-runtime orchestrator) ───

public enum ChiefRuntime: String, Codable, CaseIterable, Sendable {
    case claude, agy, codex

    public var displayName: String {
        switch self {
        case .claude: "Claude"
        case .agy: "Antigravity"
        case .codex: "Codex"
        }
    }

    public var symbolName: String {
        switch self {
        case .claude: "terminal"
        case .agy: "sparkles.rectangle.stack"
        case .codex: "cpu"
        }
    }
}

public enum ChiefThreadState: String, Codable, Sendable {
    case working
    case waitingApproval = "waiting_approval"
    case waitingInput = "waiting_input"
    case stalled
    case rateLimited = "rate_limited"
    case idle
    case done

    public var label: String {
        switch self {
        case .working: "Working"
        case .waitingApproval: "Needs Approval"
        case .waitingInput: "Needs Input"
        case .stalled: "Stalled"
        case .rateLimited: "Rate Limited"
        case .idle: "Idle"
        case .done: "Done"
        }
    }
}

public enum ChiefAutonomy: String, Codable, Sendable {
    case auto
    case handsOff = "hands_off"
}

public enum ChiefMode: String, Codable, Sendable {
    case shadow
    /// Does what Eddie hands it (the phone, `chief goal`) and only watches everything else.
    case jobs
    case live

    /// A mode this Knife doesn't know reads as watching: one new word must not cost the whole snapshot.
    public init(from decoder: Decoder) throws {
        self = ChiefMode(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .shadow
    }
}

public enum ChiefDecisionKind: String, Codable, Sendable {
    case hardStop = "hard_stop"
    case productCall = "product_call"
    case collision
    case readyToReview = "ready_to_review"
    case verifyFailed = "verify_failed"
    case approvalRequired = "approval_required"
    case circuitBreaker = "circuit_breaker"

    public var badgeLabel: String {
        switch self {
        case .hardStop: "Hard-stop"
        case .productCall: "Product Call"
        case .collision: "Collision"
        case .readyToReview: "Ready to Review"
        case .verifyFailed: "Verify Failed"
        case .approvalRequired: "Approval"
        case .circuitBreaker: "Circuit Breaker"
        }
    }

    public var symbolName: String {
        switch self {
        case .hardStop: "hand.raised.fill"
        case .productCall: "questionmark.circle.fill"
        case .collision: "exclamationmark.triangle.fill"
        case .readyToReview: "checkmark.seal.fill"
        case .verifyFailed: "xmark.octagon.fill"
        case .approvalRequired: "lock.shield.fill"
        case .circuitBreaker: "bolt.slash.fill"
        }
    }
}

public struct ChiefOverlapThread: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var branch: String?
    public var runtime: ChiefRuntime

    public init(id: String, title: String, branch: String? = nil, runtime: ChiefRuntime) {
        self.id = id; self.title = title; self.branch = branch; self.runtime = runtime
    }
}

public struct ChiefFileOverlap: Codable, Identifiable, Equatable, Sendable {
    public var file: String
    public var threads: [ChiefOverlapThread]
    public var id: String { file }

    public init(file: String, threads: [ChiefOverlapThread]) {
        self.file = file; self.threads = threads
    }
}

public struct ChiefMergedBranch: Codable, Identifiable, Equatable, Sendable {
    public var branch: String
    public var goalId: String?
    public var title: String
    public var headSha: String?
    public var mergedAt: Double
    public var id: String { branch }

    public init(branch: String, goalId: String? = nil, title: String, headSha: String? = nil, mergedAt: Double = 0) {
        self.branch = branch; self.goalId = goalId; self.title = title; self.headSha = headSha; self.mergedAt = mergedAt
    }
}

public struct ChiefPendingBranch: Codable, Identifiable, Equatable, Sendable {
    public var branch: String
    public var goalId: String?
    public var title: String
    public var reason: String
    public var id: String { branch }

    public init(branch: String, goalId: String? = nil, title: String, reason: String) {
        self.branch = branch; self.goalId = goalId; self.title = title; self.reason = reason
    }
}

public enum ChiefIntegrationStatus: String, Codable, Sendable {
    case idle, merging, verifying, fixing, green, conflict, failed

    public var label: String {
        switch self {
        case .idle: "Idle"
        case .merging: "Merging…"
        case .verifying: "Verifying…"
        case .fixing: "Auto-fixing…"
        case .green: "Combined Green"
        case .conflict: "Conflict"
        case .failed: "Verify Failed"
        }
    }
}

public struct ChiefProjectIntegration: Codable, Identifiable, Equatable, Sendable {
    public var projectKey: String
    public var repoPath: String
    public var repoName: String
    public var baseRef: String
    public var integrationBranch: String
    public var integrationWorktree: String?
    public var status: ChiefIntegrationStatus
    public var mergedBranches: [ChiefMergedBranch]
    public var pendingBranches: [ChiefPendingBranch]
    public var overlapWarnings: [ChiefFileOverlap]
    public var lastVerifyOutput: String?
    public var lastError: String?
    public var fixRounds: Int
    public var prUrl: String?
    public var activeThreadCount: Int
    public var openDecisionCount: Int
    public var updatedAt: Double

    public var id: String { projectKey }

    public init(projectKey: String, repoPath: String, repoName: String, baseRef: String = "main",
                integrationBranch: String = "chief/integrate", integrationWorktree: String? = nil,
                status: ChiefIntegrationStatus = .idle, mergedBranches: [ChiefMergedBranch] = [],
                pendingBranches: [ChiefPendingBranch] = [], overlapWarnings: [ChiefFileOverlap] = [],
                lastVerifyOutput: String? = nil, lastError: String? = nil, fixRounds: Int = 0,
                prUrl: String? = nil, activeThreadCount: Int = 0, openDecisionCount: Int = 0,
                updatedAt: Double = 0) {
        self.projectKey = projectKey; self.repoPath = repoPath; self.repoName = repoName
        self.baseRef = baseRef; self.integrationBranch = integrationBranch
        self.integrationWorktree = integrationWorktree; self.status = status
        self.mergedBranches = mergedBranches; self.pendingBranches = pendingBranches
        self.overlapWarnings = overlapWarnings; self.lastVerifyOutput = lastVerifyOutput
        self.lastError = lastError; self.fixRounds = fixRounds; self.prUrl = prUrl
        self.activeThreadCount = activeThreadCount; self.openDecisionCount = openDecisionCount
        self.updatedAt = updatedAt
    }
}

public struct ChiefActionSpec: Codable, Equatable, Sendable {
    public var type: String
    public var tabId: Int?
    public var keys: String?
    public var text: String?
    public var nativeId: String?
    public var runtime: String?
    public var dir: String?
    public var projectKey: String?
    public var claudeConfigDir: String?
    public var branch: String?
    public var baseRef: String?
    public var prTitle: String?
    public var prBody: String?
    public var appName: String?

    public init(type: String, tabId: Int? = nil, keys: String? = nil, text: String? = nil,
                nativeId: String? = nil, runtime: String? = nil, dir: String? = nil,
                projectKey: String? = nil, claudeConfigDir: String? = nil, branch: String? = nil,
                baseRef: String? = nil, prTitle: String? = nil, prBody: String? = nil,
                appName: String? = nil) {
        self.type = type; self.tabId = tabId; self.keys = keys; self.text = text
        self.nativeId = nativeId; self.runtime = runtime; self.dir = dir; self.projectKey = projectKey
        self.claudeConfigDir = claudeConfigDir; self.branch = branch; self.baseRef = baseRef
        self.prTitle = prTitle; self.prBody = prBody; self.appName = appName
    }
}

public struct ChiefThread: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var nodeId: String
    public var runtime: ChiefRuntime
    public var host: String
    public var nativeId: String
    public var claudeConfigDir: String?
    public var knifeTabId: Int?
    public var goalId: String?
    public var projectKey: String?
    public var repoPath: String?
    public var gitBranch: String?
    public var title: String
    public var state: ChiefThreadState
    public var autonomy: ChiefAutonomy
    public var isFocused: Bool
    public var focusReleasedAt: Double?
    public var nudgeCount: Int
    public var autoTurnCount: Int
    public var lastChangeAt: Double
    public var lastSummary: String?
    public var spawnedByChief: Bool
    public var updatedAt: Double

    public init(id: String, nodeId: String = "local", runtime: ChiefRuntime, host: String,
                nativeId: String, claudeConfigDir: String? = nil, knifeTabId: Int? = nil,
                goalId: String? = nil, projectKey: String? = nil, repoPath: String? = nil,
                gitBranch: String? = nil, title: String, state: ChiefThreadState,
                autonomy: ChiefAutonomy = .auto, isFocused: Bool = false, focusReleasedAt: Double? = nil,
                nudgeCount: Int = 0, autoTurnCount: Int = 0, lastChangeAt: Double = 0,
                lastSummary: String? = nil, spawnedByChief: Bool = false, updatedAt: Double = 0) {
        self.id = id; self.nodeId = nodeId; self.runtime = runtime; self.host = host
        self.nativeId = nativeId; self.claudeConfigDir = claudeConfigDir; self.knifeTabId = knifeTabId
        self.goalId = goalId; self.projectKey = projectKey; self.repoPath = repoPath; self.gitBranch = gitBranch
        self.title = title; self.state = state; self.autonomy = autonomy
        self.isFocused = isFocused; self.focusReleasedAt = focusReleasedAt; self.nudgeCount = nudgeCount
        self.autoTurnCount = autoTurnCount; self.lastChangeAt = lastChangeAt; self.lastSummary = lastSummary
        self.spawnedByChief = spawnedByChief; self.updatedAt = updatedAt
    }

    public func isFocusProtected(nowMs: Double, cooldownMs: Double = 180_000) -> Bool {
        if isFocused { return true }
        if let released = focusReleasedAt, nowMs - released < cooldownMs { return true }
        return false
    }

    public var repoDisplayName: String {
        guard let repoPath, !repoPath.isEmpty else { return "—" }
        return URL(fileURLWithPath: repoPath).lastPathComponent
    }
}

public struct ChiefGoal: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var prompt: String
    public var projectKey: String?
    public var repoPath: String?
    public var preferredRuntime: String
    public var verifyCmd: String?
    public var allowAutoMerge: Bool
    public var verifyRounds: Int
    public var criticRounds: Int
    public var status: String
    public var summary: String?
    public var prUrl: String?
    public var createdAt: Double
    public var updatedAt: Double

    public init(id: String, title: String, prompt: String, projectKey: String? = nil,
                repoPath: String? = nil, preferredRuntime: String = "auto", verifyCmd: String? = nil,
                allowAutoMerge: Bool = false, verifyRounds: Int = 0, criticRounds: Int = 0,
                status: String = "queued", summary: String? = nil, prUrl: String? = nil,
                createdAt: Double = 0, updatedAt: Double = 0) {
        self.id = id; self.title = title; self.prompt = prompt; self.projectKey = projectKey
        self.repoPath = repoPath; self.preferredRuntime = preferredRuntime; self.verifyCmd = verifyCmd
        self.allowAutoMerge = allowAutoMerge; self.verifyRounds = verifyRounds
        self.criticRounds = criticRounds; self.status = status; self.summary = summary
        self.prUrl = prUrl; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

public struct ChiefDecision: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var threadId: String?
    public var goalId: String?
    public var kind: ChiefDecisionKind
    public var title: String
    public var detail: String
    public var proposedAction: String?
    public var actionJson: ChiefActionSpec?
    public var provenance: String
    public var status: String
    public var resolution: String?
    public var createdAt: Double
    public var resolvedAt: Double?

    public init(id: String, threadId: String? = nil, goalId: String? = nil,
                kind: ChiefDecisionKind, title: String, detail: String,
                proposedAction: String? = nil, actionJson: ChiefActionSpec? = nil,
                provenance: String = "system_guard", status: String = "open",
                resolution: String? = nil, createdAt: Double = 0, resolvedAt: Double? = nil) {
        self.id = id; self.threadId = threadId; self.goalId = goalId; self.kind = kind
        self.title = title; self.detail = detail; self.proposedAction = proposedAction
        self.actionJson = actionJson; self.provenance = provenance; self.status = status
        self.resolution = resolution; self.createdAt = createdAt; self.resolvedAt = resolvedAt
    }
}

public struct ChiefAuditEntry: Codable, Identifiable, Equatable, Sendable {
    public var id: Int
    public var ts: Double
    public var mode: ChiefMode
    public var actionKey: String?
    public var threadId: String?
    public var goalId: String?
    public var action: String
    public var reason: String
    public var outcome: String

    public init(id: Int, ts: Double, mode: ChiefMode, actionKey: String? = nil,
                threadId: String? = nil, goalId: String? = nil, action: String,
                reason: String, outcome: String) {
        self.id = id; self.ts = ts; self.mode = mode; self.actionKey = actionKey
        self.threadId = threadId; self.goalId = goalId; self.action = action
        self.reason = reason; self.outcome = outcome
    }
}

public struct ChiefSnapshot: Codable, Equatable, Sendable {
    public var version: Int
    public var ts: Double
    public var mode: ChiefMode
    public var knifeConnected: Bool
    public var maxConcurrentSpawned: Int
    public var activeSpawnedCount: Int
    public var focusedTabId: Int?
    public var knifeAppActive: Bool
    public var projects: [ChiefProjectIntegration]
    public var goals: [ChiefGoal]
    public var threads: [ChiefThread]
    public var decisions: [ChiefDecision]
    public var recentAudit: [ChiefAuditEntry]

    public init(version: Int = 1, ts: Double = 0, mode: ChiefMode = .shadow,
                knifeConnected: Bool = false, maxConcurrentSpawned: Int = 4,
                activeSpawnedCount: Int = 0, focusedTabId: Int? = nil,
                knifeAppActive: Bool = false, projects: [ChiefProjectIntegration] = [],
                goals: [ChiefGoal] = [], threads: [ChiefThread] = [],
                decisions: [ChiefDecision] = [], recentAudit: [ChiefAuditEntry] = []) {
        self.version = version; self.ts = ts; self.mode = mode
        self.knifeConnected = knifeConnected; self.maxConcurrentSpawned = maxConcurrentSpawned
        self.activeSpawnedCount = activeSpawnedCount; self.focusedTabId = focusedTabId
        self.knifeAppActive = knifeAppActive; self.projects = projects; self.goals = goals
        self.threads = threads; self.decisions = decisions; self.recentAudit = recentAudit
    }

    private enum CodingKeys: String, CodingKey {
        case version, ts, mode, knifeConnected, maxConcurrentSpawned, activeSpawnedCount,
             focusedTabId, knifeAppActive, projects, goals, threads, decisions, recentAudit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        ts = try c.decode(Double.self, forKey: .ts)
        mode = try c.decode(ChiefMode.self, forKey: .mode)
        knifeConnected = try c.decode(Bool.self, forKey: .knifeConnected)
        maxConcurrentSpawned = try c.decode(Int.self, forKey: .maxConcurrentSpawned)
        activeSpawnedCount = try c.decode(Int.self, forKey: .activeSpawnedCount)
        focusedTabId = try c.decodeIfPresent(Int.self, forKey: .focusedTabId)
        knifeAppActive = try c.decode(Bool.self, forKey: .knifeAppActive)
        projects = try c.decodeIfPresent([ChiefProjectIntegration].self, forKey: .projects) ?? []
        goals = try c.decode([ChiefGoal].self, forKey: .goals)
        threads = try c.decode([ChiefThread].self, forKey: .threads)
        decisions = try c.decode([ChiefDecision].self, forKey: .decisions)
        recentAudit = try c.decode([ChiefAuditEntry].self, forKey: .recentAudit)
    }

    public static let empty = ChiefSnapshot()

    public func scoped(to projectKey: String?) -> (project: ChiefProjectIntegration?, goals: [ChiefGoal], threads: [ChiefThread], decisions: [ChiefDecision]) {
        guard let projectKey, !projectKey.isEmpty else {
            return (nil, goals, threads, decisions)
        }
        let proj = projects.first { $0.projectKey == projectKey }
        let pThreads = threads.filter { $0.projectKey == projectKey }
        let threadIds = Set(pThreads.map(\.id))
        let pGoals = goals.filter { $0.projectKey == projectKey || ($0.repoPath != nil && $0.repoPath == proj?.repoPath) }
        let goalIds = Set(pGoals.map(\.id))
        let pDecisions = decisions.filter {
            ($0.threadId.map(threadIds.contains) ?? false)
            || ($0.goalId.map(goalIds.contains) ?? false)
            || $0.actionJson?.projectKey == projectKey
        }
        return (proj, pGoals, pThreads, pDecisions)
    }
}

/// String-ID order freeze helper for Chief's Needs You list so cards never jump under a moving pointer
/// or while the user is composing an inline reply.
public enum ChiefFreeze {
    public static func frozen(held: [String], live: [String]) -> [String] {
        let liveSet = Set(live)
        var kept = held.filter { liveSet.contains($0) }
        let keptSet = Set(kept)
        for id in live where !keptSet.contains(id) {
            kept.append(id)
        }
        return kept
    }

    /// Coordination matrix between Knife's `TabModel.autoAnswer` timer and Chief.
    public static func shouldSuppressAutoAnswer(
        tabId: Int,
        connected: Bool,
        snapshot: ChiefSnapshot,
        nowMs: Double,
        cooldownMs: Double = 180_000
    ) -> Bool {
        guard connected else { return false }
        let thread = snapshot.threads.first { $0.knifeTabId == tabId }
        let hasOpenDecision = thread.map { t in
            snapshot.decisions.contains { $0.status == "open" && $0.threadId == t.id }
        } ?? false

        if hasOpenDecision { return true }
        if thread?.autonomy == .handsOff { return true }

        switch snapshot.mode {
        case .shadow:
            return false
        case .jobs where thread?.goalId == nil:
            return false // his own tab: Chief only watches it
        case .jobs, .live:
            // In live mode, Chief owns every non-focus-protected auto tab
            guard let thread else { return false }
            return !thread.isFocusProtected(nowMs: nowMs, cooldownMs: cooldownMs)
        }
    }
}
