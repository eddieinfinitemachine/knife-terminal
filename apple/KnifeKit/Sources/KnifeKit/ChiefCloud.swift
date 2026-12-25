import CloudKit
import Foundation

// ─── Chief for iPhone: iCloud ───
// Zone "ChiefZone" in the private database: threads, messages, machines and alerts (ChiefTalk.swift). The phone
// and the Macs both use `ChiefCloudStore`.
//
// Three layers, so that everything with a decision in it runs in tests:
//   ChiefCloudBase   the rules: who may write what, claims, tokens, retries, lenient decoding
//   ChiefDatabase    a zone of plain records with if-unchanged saves and change tokens
//   CloudKitZone     that, on CloudKit (the only code here a test can't reach) · FakeZone, in memory
// Every save is if-unchanged. A record that has changed is read again and the rules are applied to what is there
// now, so the phone and a Mac writing the same thread never undo each other.

public protocol ChiefCloudStore: Sendable {
    func accountAvailable() async -> Bool
    /// The zone and a silent database subscription; idempotent.
    func prepare() async throws
    /// iPhone: a visible push whenever a Mac posts a ChiefAlert.
    func setPushAlerts(_ on: Bool) async throws
    /// What changed since the last committed token: one page. `more` = commit it, then ask again.
    func changes() async throws -> ChiefChanges
    /// The caller has stored these changes: remember where they ended.
    func commit(_ changes: ChiefChanges) async
    func save(thread: TalkThread) async throws
    /// Idempotent on `message.id`. Uploads `imageFile`. Never touches a claim: only `claim` and `releaseClaim` do.
    func save(message: TalkMessage) async throws
    /// True when `machine` has the message, including when it already had it. False: another Mac does, or it is gone.
    func claim(message: TalkMessage, machine: String) async throws -> Bool
    func releaseClaim(message: TalkMessage) async throws
    func save(machine: TalkMachine) async throws
    /// Once per (thread, kind, `thread.updatedAt`): the same call again after a crash sends no second push.
    /// `text` shows on the lock screen, so never the exact text of an approval.
    func postAlert(thread: TalkThread, kind: TalkAlertKind, text: String) async throws
    /// The thread, its messages and its alerts.
    func delete(threadId: String) async throws
}

public struct ChiefChanges: Sendable {
    public var threads: [TalkThread]
    public var messages: [TalkMessage]
    public var machines: [TalkMachine]
    public var deletedThreadIds: [String]
    /// Fetched from scratch: forget what was known before applying this page. Pages after it (`more`) add to it.
    public var full: Bool
    public var more: Bool
    var token: Data?

    public init(threads: [TalkThread] = [], messages: [TalkMessage] = [], machines: [TalkMachine] = [],
                deletedThreadIds: [String] = [], full: Bool = false, more: Bool = false) {
        self.threads = threads; self.messages = messages; self.machines = machines
        self.deletedThreadIds = deletedThreadIds; self.full = full; self.more = more
    }
}

public enum ChiefCloudError: Error, Equatable, Sendable, LocalizedError {
    case offline
    case notSignedIn
    case retryLater(TimeInterval)
    case storageFull
    case tooLarge              // this record can never be saved as it is
    case conflict, zoneMissing, tokenExpired, unknownType      // handled here; a caller only sees them if that failed
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .offline: return "Can’t reach iCloud"
        case .notSignedIn: return "Not signed in to iCloud"
        case .retryLater: return "iCloud is busy"
        case .storageFull: return "iCloud storage is full"
        case .tooLarge: return "Too large for iCloud"
        case .conflict: return "Changed somewhere else at the same time"
        case .zoneMissing: return "Chief’s iCloud data is missing"
        case .tokenExpired: return "iCloud asked to start over"
        case .unknownType: return "iCloud doesn’t know this kind of record yet"
        case .other(let s): return s
        }
    }

    /// Trying the same thing again later can work.
    public var isTransient: Bool {
        switch self {
        case .offline, .notSignedIn, .retryLater, .storageFull, .conflict, .zoneMissing, .tokenExpired: return true
        case .tooLarge, .unknownType, .other: return false
        }
    }
}

// ─── A zone of plain records ───

enum ChiefField: Equatable, Sendable {
    case string(String), int(Int), date(Date), data(Data), file(URL)
}

struct ChiefRecord: @unchecked Sendable {
    let type: String
    let name: String
    var fields: [String: ChiefField] = [:]
    var saved: [String: ChiefField] = [:]     // as the server had them
    var version = 0                           // FakeZone's change tag; 0 = not on the server
    var ck: CKRecord?                         // CloudKit's change tag travels in here

    init(type: String, name: String) { self.type = type; self.name = name }
    var changed: Set<String> { Set(fields.keys).union(saved.keys).filter { fields[$0] != saved[$0] } }

    subscript(string key: String) -> String? {
        get { if case .string(let s)? = fields[key] { return s } else { return nil } }
        set { fields[key] = newValue.map { .string($0) } }
    }
    subscript(date key: String) -> Date? {
        get { if case .date(let d)? = fields[key] { return d } else { return nil } }
        set { fields[key] = newValue.map { .date($0) } }
    }
    subscript(bool key: String) -> Bool {
        get { fields[key] == .int(1) }
        set { fields[key] = .int(newValue ? 1 : 0) }
    }
    subscript(file key: String) -> URL? {
        get { if case .file(let u)? = fields[key] { return u } else { return nil } }
        set { fields[key] = newValue.map { .file($0) } }
    }
}

struct ChiefPage: Sendable {
    var records: [ChiefRecord] = []
    var deleted: [String] = []
    var token: Data?
    var more = false
}

enum ChiefSubscription: Equatable, Sendable {
    case everyChange(id: String)             // silent
    case alerts(id: String, sound: Bool)     // visible, on ChiefAlert creation
    var id: String { switch self { case .everyChange(let id), .alerts(let id, _): return id } }
}

/// Throws ChiefCloudError only.
protocol ChiefDatabase: Sendable {
    func signedIn() async -> Bool
    func makeZone() async throws
    func subscribe(_ s: ChiefSubscription) async throws
    func unsubscribe(_ id: String) async throws
    func records(_ names: [String]) async throws -> [String: ChiefRecord]
    /// All or none. `.conflict` when one of them is no longer as it was read (or exists although it was new).
    func save(_ records: [ChiefRecord]) async throws
    func delete(_ names: [String]) async throws
    func changes(since token: Data?, keys: [String]?) async throws -> ChiefPage
}

// ─── The rules ───

public class ChiefCloudBase: ChiefCloudStore, @unchecked Sendable {
    /// CloudKit takes at most this many records in one save or delete.
    static let batch = 400
    /// UserDefaults: play the default sound with an alert. Off unless set.
    public static let soundKey = "chief.alertSound"

    let db: ChiefDatabase
    let role: String?                        // "ios" | "mac"; nil (fake only): one client playing both sides
    private let defaults: UserDefaults?      // nil: the token lives as long as this object
    private let pause: @Sendable (TimeInterval) async throws -> Void
    private let lock = NSLock()
    private var heldToken: Data?
    private var ready = false
    private var quietUntil = Date.distantPast // iCloud said when to come back

    init(db: ChiefDatabase, role: String?, defaults: UserDefaults?,
         pause: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }) {
        self.db = db; self.role = role; self.defaults = defaults; self.pause = pause
    }

    // ─── Setup ───

    public func accountAvailable() async -> Bool { await db.signedIn() }

    public func prepare() async throws {
        if locked({ ready }) { return }
        try await attempt { try await self.db.makeZone() }
        // its own id next to Knife's "knife-db-<role>": both stay
        try await attempt { try await self.db.subscribe(.everyChange(id: "chief-db-\(self.role ?? "fake")")) }
        locked { ready = true }
    }

    public func setPushAlerts(_ on: Bool) async throws {
        let id = "chief-alerts"
        guard on else { return try await attempt { try await self.db.unsubscribe(id) } }
        let sub = ChiefSubscription.alerts(id: id, sound: UserDefaults.standard.bool(forKey: Self.soundKey))
        do { try await attempt { try await self.db.subscribe(sub) } }
        catch ChiefCloudError.unknownType {
            // No alert was ever saved, so (in the Development environment) the type doesn't exist yet and can't be
            // subscribed to. Saving one creates it. Nobody is subscribed at this point, so it pushes nothing.
            var seed = ChiefRecord(type: "ChiefAlert", name: "alert-seed")
            seed[string: "threadId"] = ""; seed[string: "title"] = ""; seed[string: "text"] = ""
            seed[string: "kind"] = TalkAlertKind.done.rawValue; seed[date: "createdAt"] = Date()
            let first = seed
            do { try await attempt { try await self.db.save([first]) } } catch ChiefCloudError.conflict {}
            try await attempt { try await self.db.delete([first.name]) }
            try await attempt { try await self.db.subscribe(sub) }
        }
    }

    // ─── Reading ───

    private var tokenKey: String { "chief.zoneToken.\(role ?? "fake")" }
    private var token: Data? {
        get { locked { defaults.map { $0.data(forKey: tokenKey) } ?? heldToken } }
        set { locked { if let defaults { defaults.set(newValue, forKey: tokenKey) } else { heldToken = newValue } } }
    }

    /// Start over with the next `changes()`: for a caller that lost what it had stored.
    public func forgetToken() { token = nil }

    public func changes() async throws -> ChiefChanges {
        let since = token
        var full = since == nil
        let page: ChiefPage
        do { page = try await attempt(recreateZone: false) { try await self.db.changes(since: since, keys: nil) } }
        catch ChiefCloudError.tokenExpired where since != nil {
            log("chief: change token expired, starting over")
            full = true
            page = try await attempt { try await self.db.changes(since: nil, keys: nil) }
        } catch ChiefCloudError.zoneMissing {
            log("chief: zone missing, making it again")
            token = nil; full = true
            try await attempt { try await self.db.makeZone() }
            page = try await attempt { try await self.db.changes(since: nil, keys: nil) }
        }
        var out = ChiefChanges(full: full, more: page.more)
        out.token = page.token
        for r in page.records {
            switch r.type {
            case "ChiefThread": out.threads.append(ChiefCoding.thread(r))
            case "ChiefMessage":
                var m = ChiefCoding.message(r)
                m.imageFile = m.imageFile.flatMap { ChiefCoding.keep($0, for: m.id) }
                out.messages.append(m)
            case "ChiefMachine": out.machines.append(ChiefCoding.machine(r))
            default: break // alerts are for the push alone; anything else is a newer build's
            }
        }
        out.deletedThreadIds = page.deleted.filter { $0.hasPrefix("thread-") }.map { String($0.dropFirst("thread-".count)) }
        return out
    }

    public func commit(_ changes: ChiefChanges) async {
        if let t = changes.token { token = t }
    }

    // ─── Writing ───

    public func save(thread: TalkThread) async throws {
        try await write("ChiefThread", ChiefCoding.name("thread", thread.id), readFirst: true) { [role] r in
            ChiefCoding.fill(&r, r.version == 0 && r.ck == nil ? thread : Self.merged(thread, onto: ChiefCoding.thread(r), role: role))
            return true
        }
    }

    /// Who may change what in a thread that exists. The phone creates it; after that it is the Macs' and the phone only
    /// archives it. A phone that was offline, or saves its copy again, must not put "sent" back on a thread that is done.
    static func merged(_ new: TalkThread, onto old: TalkThread, role: String?) -> TalkThread {
        var t = new
        t.createdAt = old.createdAt
        switch role {
        case "ios"?:
            t = old
            t.archived = new.archived
            if old.state == .sent, old.machine == nil { // nobody has it yet: still the phone's words
                t.title = new.title; t.lastLine = new.lastLine; t.updatedAt = max(old.updatedAt, new.updatedAt)
            }
        case "mac"?:
            t.archived = old.archived
            if new.title.isEmpty { t.title = old.title }
            t.projectName = new.projectName ?? old.projectName
            t.projectPath = new.projectPath ?? old.projectPath
            t.runtime = new.runtime ?? old.runtime
            t.kind = new.kind ?? old.kind
        default: break
        }
        return t
    }

    public func save(message: TalkMessage) async throws {
        try await write("ChiefMessage", ChiefCoding.name("msg", message.id)) { [role] r in
            let claim = (r[string: "claimedBy"], r[date: "claimedAt"])
            ChiefCoding.fill(&r, message)
            if role == nil, message.claimedBy != nil { return true }
            r[string: "claimedBy"] = claim.0; r[date: "claimedAt"] = claim.1
            return true
        }
    }

    public func claim(message: TalkMessage, machine: String) async throws -> Bool {
        try await write("ChiefMessage", ChiefCoding.name("msg", message.id), readFirst: true) { r in
            guard r.version != 0 || r.ck != nil else { return false } // gone
            if let has = r[string: "claimedBy"] { return has == machine }
            r[string: "claimedBy"] = machine; r[date: "claimedAt"] = Date()
            return true
        }
    }

    /// Gives back this caller's claim. When `message` says who claimed it, only that Mac's claim is given back.
    public func releaseClaim(message: TalkMessage) async throws {
        try await write("ChiefMessage", ChiefCoding.name("msg", message.id), readFirst: true) { r in
            guard r.version != 0 || r.ck != nil, let has = r[string: "claimedBy"] else { return false }
            if let mine = message.claimedBy, mine != has { return false }
            r[string: "claimedBy"] = nil; r[date: "claimedAt"] = nil
            return true
        }
    }

    public func save(machine: TalkMachine) async throws {
        try await write("ChiefMachine", ChiefCoding.name("machine", machine.id), readFirst: true) { r in
            ChiefCoding.fill(&r, machine)
            return true
        }
    }

    public func postAlert(thread: TalkThread, kind: TalkAlertKind, text: String) async throws {
        // The push fires when the record is created, so its name is the event: the same event again is the same record.
        let at = Int((thread.updatedAt.timeIntervalSince1970 * 1000).rounded())
        var r = ChiefRecord(type: "ChiefAlert", name: ChiefCoding.name("alert", "\(thread.id)-\(at)-\(kind.rawValue)"))
        r[string: "threadId"] = thread.id
        r[string: "title"] = String(thread.title.prefix(100))
        r[string: "kind"] = kind.rawValue
        r[string: "text"] = String(text.prefix(240))
        r[date: "createdAt"] = Date()
        let alert = r
        do { try await attempt { try await self.db.save([alert]) } } catch ChiefCloudError.conflict {} // already posted
    }

    public func delete(threadId: String) async throws {
        // Found by walking the zone, not by query: a query needs an index that Production only has after a schema deploy.
        var names: [String] = [], from: Data?
        while true {
            let since = from
            let page = try await attempt { try await self.db.changes(since: since, keys: ["threadId"]) }
            names += page.records.filter { $0[string: "threadId"] == threadId }.map(\.name)
            guard page.more, let next = page.token else { break }
            from = next
        }
        // the thread last: if this stops half way it is still there to delete again
        names.append(ChiefCoding.name("thread", threadId))
        for i in stride(from: 0, to: names.count, by: Self.batch) {
            let some = Array(names[i..<min(i + Self.batch, names.count)])
            try await attempt { try await self.db.delete(some) }
        }
    }

    // ─── Under them ───

    /// Applies `change` to the record as it is on the server and saves it if-unchanged, reading it again when someone
    /// got in between. `change` returns false for "leave it": that is also what this then returns.
    /// Without `readFirst` it is taken to be new (one request); if it isn't, it is read after all.
    @discardableResult
    private func write(_ type: String, _ name: String, readFirst: Bool = false, _ change: @Sendable (inout ChiefRecord) -> Bool) async throws -> Bool {
        var known = readFirst ? nil : ChiefRecord(type: type, name: name)
        for _ in 0..<6 {
            var r: ChiefRecord
            if let k = known { r = k }
            else { r = try await attempt { try await self.db.records([name])[name] } ?? ChiefRecord(type: type, name: name) }
            guard change(&r) else { return false }
            if r.changed.isEmpty { return true } // already so
            let out = r
            do { try await attempt { try await self.db.save([out]) }; return true }
            catch ChiefCloudError.conflict { known = nil }
        }
        throw ChiefCloudError.conflict
    }

    /// Runs one request: makes the zone again if it is gone, and waits when iCloud says to. A long wait is the
    /// caller's: until it is over, calls fail at once instead of asking again.
    private func attempt<T>(recreateZone: Bool = true, _ body: () async throws -> T) async throws -> T {
        let wait = locked { quietUntil }.timeIntervalSinceNow
        if wait > 0 { throw ChiefCloudError.retryLater(wait) }
        var remade = false, tries = 0
        while true {
            do { return try await body() }
            catch ChiefCloudError.zoneMissing where recreateZone && !remade {
                remade = true
                token = nil // it was the old zone's
                try await db.makeZone()
            } catch ChiefCloudError.retryLater(let seconds) {
                tries += 1
                guard tries <= 3, seconds <= 10 else {
                    locked { quietUntil = Date().addingTimeInterval(seconds) }
                    throw ChiefCloudError.retryLater(seconds)
                }
                try await pause(seconds + .random(in: 0...0.5))
            }
        }
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private func log(_ s: String) { if defaults != nil { CloudSync.log(s) } } // the fake stays out of the real log
}

// ─── Records ⇄ values. Lenient: an unknown value or a missing field never drops a record ───

enum ChiefCoding {
    /// Record names are ASCII and at most 255 characters.
    static func name(_ prefix: String, _ id: String) -> String {
        prefix + "-" + String(String.UnicodeScalarView(id.unicodeScalars.map { $0.isASCII ? $0 : "-" }).prefix(240))
    }
    static func id(_ r: ChiefRecord, _ prefix: String) -> String { String(r.name.dropFirst(prefix.count + 1)) }
    static func json<T: Encodable>(_ v: T) -> String? { (try? JSONEncoder().encode(v)).flatMap { String(data: $0, encoding: .utf8) } }

    static func fill(_ r: inout ChiefRecord, _ t: TalkThread) {
        r[string: "title"] = t.title; r[string: "state"] = t.state.rawValue
        r[string: "projectName"] = t.projectName; r[string: "projectPath"] = t.projectPath
        r[string: "runtime"] = t.runtime; r[string: "kind"] = t.kind; r[string: "machine"] = t.machine
        r[date: "leaseUntil"] = t.leaseUntil; r[string: "lastLine"] = String(t.lastLine.prefix(500))
        r[date: "createdAt"] = t.createdAt; r[date: "updatedAt"] = t.updatedAt; r[bool: "archived"] = t.archived
    }

    static func thread(_ r: ChiefRecord) -> TalkThread {
        TalkThread(id: id(r, "thread"), title: r[string: "title"] ?? "",
                   // a state only a newer Mac knows: that Mac has it and is on it
                   state: r[string: "state"].map { TalkThreadState(rawValue: $0) ?? .working } ?? .sent,
                   projectName: r[string: "projectName"], projectPath: r[string: "projectPath"], runtime: r[string: "runtime"],
                   kind: r[string: "kind"], machine: r[string: "machine"], leaseUntil: r[date: "leaseUntil"],
                   lastLine: r[string: "lastLine"] ?? "", createdAt: r[date: "createdAt"] ?? .distantPast,
                   updatedAt: r[date: "updatedAt"] ?? r[date: "createdAt"] ?? .distantPast, archived: r[bool: "archived"])
    }

    static func fill(_ r: inout ChiefRecord, _ m: TalkMessage) {
        r[string: "threadId"] = m.threadId; r[string: "role"] = m.role.rawValue; r[string: "kind"] = m.kind.rawValue
        r[string: "text"] = m.text; r[string: "payload"] = json(m.payload); r[string: "replyTo"] = m.replyTo
        r[date: "createdAt"] = m.createdAt; r[string: "claimedBy"] = m.claimedBy; r[date: "claimedAt"] = m.claimedAt
        if let f = m.imageFile, FileManager.default.fileExists(atPath: f.path) { r[file: "image"] = f }
    }

    static func message(_ r: ChiefRecord) -> TalkMessage {
        // An unknown role is taken for Chief's and an unknown kind for a notice: shown, never acted on.
        let payload = r[string: "payload"].flatMap { try? JSONDecoder().decode(TalkPayload.self, from: Data($0.utf8)) }
        return TalkMessage(id: id(r, "msg"), threadId: r[string: "threadId"] ?? "",
                           role: r[string: "role"].flatMap(TalkRole.init) ?? .chief,
                           kind: r[string: "kind"].flatMap(TalkMessageKind.init) ?? .notice,
                           text: r[string: "text"] ?? "", payload: payload ?? TalkPayload(), replyTo: r[string: "replyTo"],
                           createdAt: r[date: "createdAt"] ?? .distantPast, claimedBy: r[string: "claimedBy"],
                           claimedAt: r[date: "claimedAt"], imageFile: r[file: "image"])
    }

    static func fill(_ r: inout ChiefRecord, _ m: TalkMachine) {
        r[string: "displayName"] = m.displayName; r[string: "role"] = m.role.rawValue; r[date: "lastSeen"] = m.lastSeen
        r[string: "projects"] = json(m.projects)
    }

    static func machine(_ r: ChiefRecord) -> TalkMachine {
        let id = id(r, "machine")
        let projects = r[string: "projects"].flatMap { try? JSONDecoder().decode([LenientProject].self, from: Data($0.utf8)) } ?? []
        return TalkMachine(id: id, displayName: r[string: "displayName"] ?? id, role: r[string: "role"].flatMap(TalkMachineRole.init) ?? .off,
                           lastSeen: r[date: "lastSeen"] ?? .distantPast, projects: projects.compactMap(\.project))
    }

    /// One odd entry doesn't cost the list, and a count that is missing is not a zero: that would call it safe.
    private struct LenientProject: Decodable {
        var project: TalkProject?
        private enum Key: String, CodingKey { case name, path, remote, branch, head, dirty, unpushed, checkedAt }
        init(from decoder: Decoder) throws {
            guard let c = try? decoder.container(keyedBy: Key.self), let path = try? c.decode(String.self, forKey: .path) else { return }
            func text(_ k: Key) -> String? { try? c.decode(String.self, forKey: k) }
            project = TalkProject(name: text(.name) ?? (path as NSString).lastPathComponent, path: path, remote: text(.remote),
                                  branch: text(.branch), head: text(.head), dirty: (try? c.decode(Int.self, forKey: .dirty)) ?? -1,
                                  unpushed: (try? c.decode(Int.self, forKey: .unpushed)) ?? -1,
                                  checkedAt: (try? c.decode(Date.self, forKey: .checkedAt)) ?? .distantPast)
        }
    }

    /// CloudKit's copy of an asset is temporary and has no extension: this one stays until Caches is cleared.
    static func keep(_ file: URL, for id: String) -> URL? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        let head = [UInt8]((try? h.read(upToCount: 12)) ?? Data()); try? h.close()
        let ext: String
        switch head.prefix(4) {
        case [0x89, 0x50, 0x4E, 0x47]: ext = "png"
        case [0x47, 0x49, 0x46, 0x38]: ext = "gif"
        case _ where head.starts(with: [0xFF, 0xD8]): ext = "jpg"
        case _ where head.count == 12 && Array(head[4..<8]) == Array("ftyp".utf8): ext = "heic"
        default: ext = file.pathExtension.isEmpty ? "img" : file.pathExtension
        }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("chief-images", isDirectory: true)
        let to = dir.appendingPathComponent(name("msg", id).replacingOccurrences(of: "/", with: "-") + "." + ext)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: to.path) { return to } // a message's image never changes
        return (try? FileManager.default.copyItem(at: file, to: to)) != nil ? to : nil
    }
}

// ─── CloudKit ───

/// The real one. Needs the iCloud entitlement: CKContainer stops a process that hasn't got it.
public final class ChiefCloud: ChiefCloudBase, @unchecked Sendable {
    public init(role: String) {
        super.init(db: CloudKitZone(), role: role, defaults: .standard)
    }
}

final class CloudKitZone: ChiefDatabase, @unchecked Sendable {
    private let container = CKContainer(identifier: CloudSync.containerID)
    private var db: CKDatabase { container.privateCloudDatabase }
    private let zone = ChiefTalk.zoneID

    /// The default is to keep trying for 7 days: one lost save would hold everything behind it.
    private func run<T>(_ body: @escaping @Sendable (CKDatabase) async throws -> T) async throws -> T {
        let c = CKOperation.Configuration()
        c.timeoutIntervalForRequest = 30; c.timeoutIntervalForResource = 60; c.qualityOfService = .userInitiated
        do { return try await db.configuredWith(configuration: c, body: body) } catch { throw Self.plain(error) }
    }

    static func plain(_ error: Error) -> Error {
        if error is ChiefCloudError || error is CancellationError { return error }
        guard let e = error as? CKError else {
            return (error as NSError).domain == NSURLErrorDomain ? ChiefCloudError.offline : ChiefCloudError.other(error.localizedDescription)
        }
        switch e.code {
        case .partialFailure:
            // in an atomic batch every other record fails with "batch request failed": find the cause
            let all = e.partialErrorsByItemID.map { Array($0.values) } ?? []
            guard let cause = all.first(where: { ($0 as? CKError)?.code != .batchRequestFailed }) ?? all.first else { return ChiefCloudError.other(e.localizedDescription) }
            return plain(cause)
        case .networkUnavailable, .networkFailure: return ChiefCloudError.offline
        case .notAuthenticated, .accountTemporarilyUnavailable: return ChiefCloudError.notSignedIn
        case .zoneBusy, .serviceUnavailable, .requestRateLimited: return ChiefCloudError.retryLater(e.retryAfterSeconds ?? 3)
        case .quotaExceeded: return ChiefCloudError.storageFull
        case .limitExceeded: return ChiefCloudError.tooLarge
        case .serverRecordChanged: return ChiefCloudError.conflict
        case .zoneNotFound, .userDeletedZone: return ChiefCloudError.zoneMissing
        case .changeTokenExpired: return ChiefCloudError.tokenExpired
        case .unknownItem: return ChiefCloudError.unknownType
        default:
            CloudSync.log("chief: \(e)")
            return ChiefCloudError.other(e.localizedDescription)
        }
    }

    func signedIn() async -> Bool { (try? await container.accountStatus()) == .available }

    func makeZone() async throws {
        try await run { db in
            let res = try await db.modifyRecordZones(saving: [CKRecordZone(zoneID: self.zone)], deleting: [])
            for r in res.saveResults.values { _ = try r.get() } // a zone's failure doesn't throw by itself
        }
    }

    func subscribe(_ s: ChiefSubscription) async throws {
        let info = CKSubscription.NotificationInfo()
        let sub: CKSubscription
        switch s {
        case .everyChange(let id):
            sub = CKDatabaseSubscription(subscriptionID: id)
            info.shouldSendContentAvailable = true
        case .alerts(let id, let sound):
            let q = CKQuerySubscription(recordType: "ChiefAlert", predicate: NSPredicate(value: true), subscriptionID: id, options: .firesOnRecordCreation)
            q.zoneID = zone
            sub = q
            info.titleLocalizationKey = "CHIEF_ALERT_TITLE"; info.titleLocalizationArgs = ["title"]
            info.alertLocalizationKey = "CHIEF_ALERT_BODY"; info.alertLocalizationArgs = ["text"]
            info.category = "CHIEF_ALERT"
            info.shouldSendMutableContent = true
            info.desiredKeys = ["threadId", "kind"]
            if sound { info.soundName = "default" }
        }
        sub.notificationInfo = info
        try await run { db in
            let res = try await db.modifySubscriptions(saving: [sub], deleting: [])
            for r in res.saveResults.values {
                do { _ = try r.get() }
                catch let e as CKError where e.code == .serverRejectedRequest && "\(e)".localizedCaseInsensitiveContains("duplicate") {
                    // an identical subscription under another id (Knife's) already sends these pushes
                    CloudSync.log("chief: \(s.id) not needed, an identical subscription exists")
                }
            }
        }
    }

    func unsubscribe(_ id: String) async throws {
        try await run { db in _ = try await db.modifySubscriptions(saving: [], deleting: [id]) }
    }

    func records(_ names: [String]) async throws -> [String: ChiefRecord] {
        try await run { db in
            var out: [String: ChiefRecord] = [:]
            for (id, result) in try await db.records(for: names.map { CKRecord.ID(recordName: $0, zoneID: self.zone) }) {
                do { out[id.recordName] = Self.plain(try result.get()) }
                catch let e as CKError where e.code == .unknownItem {} // not there
            }
            return out
        }
    }

    func save(_ records: [ChiefRecord]) async throws {
        let ck = records.map { r -> CKRecord in
            let c = r.ck ?? CKRecord(recordType: r.type, recordID: CKRecord.ID(recordName: r.name, zoneID: zone))
            for key in r.changed {
                switch r.fields[key] {
                case .string(let v)?: c[key] = v as CKRecordValue
                case .int(let v)?: c[key] = v as CKRecordValue
                case .date(let v)?: c[key] = v as CKRecordValue
                case .data(let v)?: c[key] = v as CKRecordValue
                case .file(let v)?: c[key] = CKAsset(fileURL: v)
                case nil: c[key] = nil
                }
            }
            return c
        }
        try await run { db in
            let res = try await db.modifyRecords(saving: ck, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true)
            let failures = res.saveResults.values.compactMap { r -> Error? in if case .failure(let e) = r { return e } else { return nil } }
            if let e = failures.first(where: { ($0 as? CKError)?.code != .batchRequestFailed }) ?? failures.first { throw e }
        }
    }

    func delete(_ names: [String]) async throws {
        try await run { db in
            let res = try await db.modifyRecords(saving: [], deleting: names.map { CKRecord.ID(recordName: $0, zoneID: self.zone) }, atomically: false)
            for r in res.deleteResults.values {
                do { try r.get() } catch let e as CKError where e.code == .unknownItem {} // already gone
            }
        }
    }

    func changes(since token: Data?, keys: [String]?) async throws -> ChiefPage {
        let since = token.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
        return try await run { db in
            let res = try await db.recordZoneChanges(inZoneWith: self.zone, since: since, desiredKeys: keys)
            var page = ChiefPage(more: res.moreComing)
            for (id, r) in res.modificationResultsByID {
                switch r {
                case .success(let m): page.records.append(Self.plain(m.record))
                case .failure(let e): CloudSync.log("chief: record \(id.recordName) failed: \(e)")
                }
            }
            page.deleted = res.deletions.map(\.recordID.recordName)
            page.token = try? NSKeyedArchiver.archivedData(withRootObject: res.changeToken, requiringSecureCoding: true)
            return page
        }
    }

    private static func plain(_ c: CKRecord) -> ChiefRecord {
        var r = ChiefRecord(type: c.recordType, name: c.recordID.recordName)
        for key in c.allKeys() {
            switch c[key] {
            case let v as String: r.fields[key] = .string(v)
            case let v as Date: r.fields[key] = .date(v)
            case let v as Data: r.fields[key] = .data(v)
            case let v as CKAsset: r.fields[key] = v.fileURL.map { .file($0) }
            case let v as Int: r.fields[key] = .int(v)
            default: break
            }
        }
        r.saved = r.fields; r.ck = c
        return r
    }
}

// ─── In memory ───

/// The same rules over a zone in memory, for tests, `--qa chief-bridge` and the phone's demo mode. `FakeChiefCloud()`
/// is one client that may write anything (it can play the Mac as well); `peer(role:)` is another client of the
/// same zone with its own change token: a phone ("ios") and as many Macs ("mac") as needed.
public final class FakeChiefCloud: ChiefCloudBase, @unchecked Sendable {
    let zone: FakeZone

    public convenience init() { self.init(zone: FakeZone(), role: nil) }
    init(zone: FakeZone, role: String?) {
        self.zone = zone
        super.init(db: zone, role: role, defaults: nil, pause: { _ in })
    }

    public func peer(role: String) -> FakeChiefCloud { FakeChiefCloud(zone: zone, role: role) }

    /// Alerts posted so far, oldest first: one for each push.
    public var pushes: [(threadId: String, title: String, kind: String, text: String)] { zone.pushes }
    /// Everything in the zone, as a client that starts from nothing would see it.
    public func everything() async throws -> ChiefChanges {
        let all = peer(role: "look")
        var out = ChiefChanges(full: true), more = true
        while more {
            let c = try await all.changes()
            await all.commit(c)
            out.threads += c.threads; out.messages += c.messages; out.machines += c.machines
            more = c.more
        }
        return out
    }
}

final class FakeZone: ChiefDatabase, @unchecked Sendable {
    private struct Entry { var record: ChiefRecord; var seq: Int }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:], gone: [String: Int] = [:]
    private var seq = 0, epoch = 0, exists = false, types = Set<String>()
    private var _pushes: [(threadId: String, title: String, kind: String, text: String)] = []
    private var _subscriptions: [String: ChiefSubscription] = ["knife-db-mac": .everyChange(id: "knife-db-mac")]
    private var failures: [(op: String, error: ChiefCloudError)] = []
    private var _calls: [String] = []

    var account = true, pageSize = 200
    /// As CloudKit's Development environment: a type can't be subscribed to before a record of it was saved.
    var strictTypes = false
    /// Called before a save is applied, with the zone unlocked: the place to get in between.
    var beforeSave: (@Sendable (ChiefRecord) async -> Void)?

    var pushes: [(threadId: String, title: String, kind: String, text: String)] { locked { _pushes } }
    var subscriptions: [String: ChiefSubscription] { locked { _subscriptions } }
    var calls: [String] { locked { _calls } }
    func names(_ prefix: String) -> [String] { locked { entries.keys.filter { $0.hasPrefix(prefix) }.sorted() } }
    func expireTokens() { locked { epoch += 1 } }
    func wipe() { locked { entries = [:]; gone = [:]; exists = false; epoch += 1 } }
    /// The next call of `op` ("save", "changes", …; "" = any) fails like this.
    func fail(_ op: String, _ error: ChiefCloudError, times: Int = 1) { locked { for _ in 0..<times { failures.append((op, error)) } } }
    /// Puts a record in as another build might have written it.
    func plant(_ r: ChiefRecord) { locked { exists = true; put(r) } }

    private func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
    private func call(_ op: String, needsZone: Bool = true) throws {
        _calls.append(op)
        if let i = failures.firstIndex(where: { $0.op == op || $0.op.isEmpty }) { throw failures.remove(at: i).error }
        if needsZone, !exists { throw ChiefCloudError.zoneMissing }
    }
    private func put(_ r: ChiefRecord) {
        seq += 1
        var s = r
        s.version = seq; s.saved = s.fields
        types.insert(r.type)
        if r.type == "ChiefAlert", entries[r.name] == nil, _subscriptions["chief-alerts"] != nil || !strictTypes {
            _pushes.append((r[string: "threadId"] ?? "", r[string: "title"] ?? "", r[string: "kind"] ?? "", r[string: "text"] ?? ""))
        }
        entries[r.name] = Entry(record: s, seq: seq); gone[r.name] = nil
    }

    func signedIn() async -> Bool { locked { _calls.append("account"); return account } }
    func makeZone() async throws { try locked { try call("zone", needsZone: false); exists = true } }
    func subscribe(_ s: ChiefSubscription) async throws {
        try locked {
            try call("subscribe", needsZone: false)
            if strictTypes, case .alerts = s, !types.contains("ChiefAlert") { throw ChiefCloudError.unknownType }
            _subscriptions[s.id] = s
        }
    }
    func unsubscribe(_ id: String) async throws { try locked { try call("subscribe", needsZone: false); _subscriptions[id] = nil } }
    func records(_ names: [String]) async throws -> [String: ChiefRecord] {
        try locked { try call("records"); return names.reduce(into: [:]) { $0[$1] = entries[$1]?.record } }
    }
    func save(_ records: [ChiefRecord]) async throws {
        if let hook = beforeSave { for r in records { await hook(r) } }
        try locked {
            try call("save")
            if records.count > ChiefCloudBase.batch { throw ChiefCloudError.tooLarge }
            for r in records where r.version != (entries[r.name]?.record.version ?? 0) { throw ChiefCloudError.conflict }
            for r in records {
                let size = r.fields.values.reduce(0) { if case .string(let s) = $1 { return $0 + s.utf8.count } else { return $0 } }
                if size > 1_000_000 { throw ChiefCloudError.tooLarge }
            }
            records.forEach(put)
        }
    }
    func delete(_ names: [String]) async throws {
        try locked {
            try call("delete")
            if names.count > ChiefCloudBase.batch { throw ChiefCloudError.tooLarge }
            for n in names where entries.removeValue(forKey: n) != nil { seq += 1; gone[n] = seq }
        }
    }
    func changes(since token: Data?, keys: [String]?) async throws -> ChiefPage {
        try locked {
            try call("changes")
            var after = 0
            if let token {
                let parts = String(decoding: token, as: UTF8.self).split(separator: ":").compactMap { Int($0) }
                guard parts.count == 2, parts[0] == epoch else { throw ChiefCloudError.tokenExpired }
                after = parts[1]
            }
            let all = (entries.map { ($0.value.seq, $0.key) } + gone.map { ($0.value, $0.key) }).filter { $0.0 > after }.sorted { $0.0 < $1.0 }
            var page = ChiefPage(more: all.count > pageSize)
            for (_, name) in all.prefix(pageSize) {
                if let e = entries[name] { page.records.append(e.record) } else if token != nil { page.deleted.append(name) }
            }
            page.token = Data("\(epoch):\(all.prefix(pageSize).last?.0 ?? after)".utf8)
            return page
        }
    }
}
