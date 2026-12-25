import CloudKit
import Foundation

// ─── Chief for iPhone: what the phone and the Macs say to each other ───
// Private database, zone "ChiefZone" (its own, so no Knife build fetches these). Design and rules:
// docs/superpowers/specs/2026-12-25-chief-phone-design.md
//   ChiefThread  — one piece of work. The phone creates it; the Mac that claimed it writes state after that.
//   ChiefMessage — append-only. The phone writes role "you"; a Mac writes role "chief".
//   ChiefMachine — one per Mac: role, last seen, and how fresh its projects are.
//   ChiefAlert   — written by a Mac when Eddie is needed or work is finished; a query subscription turns it into a push.
// Swift names carry a Talk prefix (ChiefModels.swift has its own ChiefThread for the Mac view); record types are ChiefThread etc.
// Swift names carry a Talk prefix (ChiefModels.swift has its own ChiefThread for the Mac view); record types are ChiefThread etc.
// Enum fields decode leniently: an unknown value from a newer build must never drop a record.

public enum ChiefTalk {
    public static let zoneName = "ChiefZone"
    public static let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    /// How long a request waits for the MacBook before the backup may take it.
    public static let backupDelay: TimeInterval = 60
    /// A working Mac renews its lease every `leaseRenewal`; past `leaseUntil` it is taken to be asleep.
    public static let leaseLength: TimeInterval = 300
    public static let leaseRenewal: TimeInterval = 60
    public static let waitForPrimary = "Wait for the MacBook"
    public static let useGitHubVersion = "Use the GitHub version"
}

public enum TalkThreadState: String, Codable, Sendable, CaseIterable {
    case sent           // waiting for a Mac
    case working
    case needsYou = "needs_you"
    case done
    case failed
    case stopped
    case waiting        // Eddie chose to wait for the MacBook
}

public enum TalkRole: String, Codable, Sendable { case you, chief }

public enum TalkMessageKind: String, Codable, Sendable {
    case request        // you: new work or a follow-up
    case answer         // you: reply to a question or approval (`replyTo`)
    case command        // you: stop / retarget (`command`)
    case started, progress, question, approval, result, notice   // chief
}

public enum TalkMachineRole: String, Codable, Sendable { case off, primary, backup }

public struct TalkLink: Codable, Sendable, Equatable, Hashable {
    public var title: String
    public var url: String
    public init(title: String, url: String) { self.title = title; self.url = url }
}

public struct TalkThread: Identifiable, Codable, Sendable, Equatable {
    public var id: String                // uuid; record name "thread-<id>"
    public var title: String
    public var state: TalkThreadState
    public var projectName: String?
    public var projectPath: String?
    public var runtime: String?          // claude | agy | codex
    public var kind: String?             // code | question | errand
    public var machine: String?          // the Mac that has it
    public var leaseUntil: Date?
    public var lastLine: String          // newest message, for the list
    public var createdAt: Date
    public var updatedAt: Date
    public var archived: Bool

    public init(id: String = UUID().uuidString, title: String, state: TalkThreadState = .sent, projectName: String? = nil,
                projectPath: String? = nil, runtime: String? = nil, kind: String? = nil, machine: String? = nil,
                leaseUntil: Date? = nil, lastLine: String = "", createdAt: Date = Date(), updatedAt: Date = Date(), archived: Bool = false) {
        self.id = id; self.title = title; self.state = state; self.projectName = projectName; self.projectPath = projectPath
        self.runtime = runtime; self.kind = kind; self.machine = machine; self.leaseUntil = leaseUntil; self.lastLine = lastLine
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.archived = archived
    }

    /// Working, but its Mac stopped renewing: asleep, shut or offline.
    public func isStalled(now: Date = Date()) -> Bool {
        state == .working && (leaseUntil.map { $0 < now } ?? false)
    }
}

/// The part of a message that varies by kind, stored as one JSON string so a new detail needs no new field.
public struct TalkPayload: Codable, Sendable, Equatable {
    public var choices: [String]?
    public var choice: String?
    public var approved: Bool?
    public var approvalTitle: String?
    public var exact: String?            // approval: word for word what will be sent or run
    public var actionKind: String?       // send | deploy | spend | merge | delete | schema | other
    public var links: [TalkLink]?
    public var ok: Bool?
    public var command: String?          // stop | retarget
    public var projectPath: String?
    public var runtime: String?
    public init() {}
}

public struct TalkMessage: Identifiable, Codable, Sendable, Equatable {
    public var id: String                // record name "msg-<id>"
    public var threadId: String
    public var role: TalkRole
    public var kind: TalkMessageKind
    public var text: String
    public var payload: TalkPayload
    public var replyTo: String?
    public var createdAt: Date
    public var claimedBy: String?        // role "you" only: the Mac that took it. Set with an if-unchanged save.
    public var claimedAt: Date?
    public var imageFile: URL?           // local file of the record's `image` asset

    public init(id: String = UUID().uuidString, threadId: String, role: TalkRole, kind: TalkMessageKind, text: String,
                payload: TalkPayload = TalkPayload(), replyTo: String? = nil, createdAt: Date = Date(),
                claimedBy: String? = nil, claimedAt: Date? = nil, imageFile: URL? = nil) {
        self.id = id; self.threadId = threadId; self.role = role; self.kind = kind; self.text = text; self.payload = payload
        self.replyTo = replyTo; self.createdAt = createdAt; self.claimedBy = claimedBy; self.claimedAt = claimedAt; self.imageFile = imageFile
    }
}

/// One project as its Mac last saw it. `safeElsewhere` is the whole freshness rule.
public struct TalkProject: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var name: String
    public var path: String
    public var remote: String?
    public var branch: String?
    public var head: String?
    public var dirty: Int
    public var unpushed: Int
    public var checkedAt: Date
    public var id: String { remote ?? path }
    public init(name: String, path: String, remote: String?, branch: String?, head: String?, dirty: Int, unpushed: Int, checkedAt: Date) {
        self.name = name; self.path = path; self.remote = remote; self.branch = branch; self.head = head
        self.dirty = dirty; self.unpushed = unpushed; self.checkedAt = checkedAt
    }
    public var safeElsewhere: Bool { remote != nil && dirty == 0 && unpushed == 0 }
}

public struct TalkMachine: Identifiable, Codable, Sendable, Equatable {
    public var id: String                // machine name; record name "machine-<id>"
    public var displayName: String       // "MacBook", "HQ mini"
    public var role: TalkMachineRole
    public var lastSeen: Date
    public var projects: [TalkProject]
    public init(id: String, displayName: String, role: TalkMachineRole, lastSeen: Date, projects: [TalkProject]) {
        self.id = id; self.displayName = displayName; self.role = role; self.lastSeen = lastSeen; self.projects = projects
    }
}

public enum TalkAlertKind: String, Codable, Sendable { case needsYou = "needs_you", done, failed }

// ─── The two decisions worth testing on their own ───

public enum TalkClaim {
    /// May this Mac take this message now?
    public static func mayClaim(_ m: TalkMessage, thread: TalkThread?, me: String, role: TalkMachineRole, now: Date = Date()) -> Bool {
        guard m.role == .you, m.claimedBy == nil, role != .off else { return false }
        if role == .primary { return thread?.machine == nil || thread?.machine == me || thread?.state == .waiting }
        if thread?.machine == me { return true }                 // its own thread: no wait
        if thread?.state == .waiting { return false }            // Eddie said wait for the MacBook
        if m.kind != .request { return false }                   // an answer belongs to the Mac that asked
        return now.timeIntervalSince(m.createdAt) >= ChiefTalk.backupDelay
    }

    public enum BackupPlan: Equatable, Sendable { case run, ask(canUseGitHub: Bool) }

    /// What the backup does with a request, given the primary's view of the project (nil project: none involved).
    /// A project the primary never reported counts as not safe: the backup cannot know what it is missing.
    public static func backupPlan(projectInvolved: Bool, primaryView: TalkProject?, localRemote: String?) -> BackupPlan {
        guard projectInvolved else { return .run }
        if let p = primaryView { return p.safeElsewhere ? .run : .ask(canUseGitHub: p.remote != nil) }
        return .ask(canUseGitHub: localRemote != nil)
    }
}
