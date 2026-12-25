import Foundation
import KnifeKit

// ─── DELETE THIS FILE AT MERGE ───
// The same protocol, changes struct and two types that KnifeKit/ChiefCloud.swift provides. The app codes only
// against `ChiefCloudStore`, makes the real store as `ChiefCloud(role: "ios")` and the fake as `FakeChiefCloud()`.

public protocol ChiefCloudStore: Sendable {
    func accountAvailable() async -> Bool
    func prepare() async throws
    func setPushAlerts(_ on: Bool) async throws
    func changes() async throws -> ChiefChanges
    func commit(_ changes: ChiefChanges) async
    func save(thread: TalkThread) async throws
    func save(message: TalkMessage) async throws
    func claim(message: TalkMessage, machine: String) async throws -> Bool
    func releaseClaim(message: TalkMessage) async throws
    func save(machine: TalkMachine) async throws
    func postAlert(thread: TalkThread, kind: TalkAlertKind, text: String) async throws
    func delete(threadId: String) async throws
}

public struct ChiefChanges: Sendable {
    public var threads: [TalkThread]
    public var messages: [TalkMessage]
    public var machines: [TalkMachine]
    public var deletedThreadIds: [String]
    public var full: Bool
    public var more: Bool
    public init(threads: [TalkThread] = [], messages: [TalkMessage] = [], machines: [TalkMachine] = [],
                deletedThreadIds: [String] = [], full: Bool = false, more: Bool = false) {
        self.threads = threads; self.messages = messages; self.machines = machines
        self.deletedThreadIds = deletedThreadIds; self.full = full; self.more = more
    }
}

/// Stands where the real store will be. It reaches nothing: no iCloud call exists in this file.
public struct ChiefCloud: ChiefCloudStore {
    struct NotBuilt: Error {}
    public init(role: String) {}
    public func accountAvailable() async -> Bool { false }
    public func prepare() async throws { throw NotBuilt() }
    public func setPushAlerts(_ on: Bool) async throws { throw NotBuilt() }
    public func changes() async throws -> ChiefChanges { throw NotBuilt() }
    public func commit(_ changes: ChiefChanges) async {}
    public func save(thread: TalkThread) async throws { throw NotBuilt() }
    public func save(message: TalkMessage) async throws { throw NotBuilt() }
    public func claim(message: TalkMessage, machine: String) async throws -> Bool { throw NotBuilt() }
    public func releaseClaim(message: TalkMessage) async throws { throw NotBuilt() }
    public func save(machine: TalkMachine) async throws { throw NotBuilt() }
    public func postAlert(thread: TalkThread, kind: TalkAlertKind, text: String) async throws { throw NotBuilt() }
    public func delete(threadId: String) async throws { throw NotBuilt() }
}

/// The zone in memory. Saving a record that exists replaces it, as a save on the same record name does.
public actor FakeChiefCloud: ChiefCloudStore {
    private var threads: [String: TalkThread] = [:]
    private var messages: [String: TalkMessage] = [:]
    private var machines: [String: TalkMachine] = [:]
    private var pending = ChiefChanges()

    public init() {}
    public func accountAvailable() async -> Bool { true }
    public func prepare() async throws {}
    public func setPushAlerts(_ on: Bool) async throws {}
    public func changes() async throws -> ChiefChanges { pending }
    public func commit(_ changes: ChiefChanges) async { // what was saved since `changes` stays pending
        pending.threads.removeFirst(min(changes.threads.count, pending.threads.count))
        pending.messages.removeFirst(min(changes.messages.count, pending.messages.count))
        pending.machines.removeFirst(min(changes.machines.count, pending.machines.count))
        pending.deletedThreadIds.removeFirst(min(changes.deletedThreadIds.count, pending.deletedThreadIds.count))
    }
    public func save(thread: TalkThread) async throws { threads[thread.id] = thread; pending.threads.append(thread) }
    public func save(message: TalkMessage) async throws { messages[message.id] = message; pending.messages.append(message) }
    public func claim(message: TalkMessage, machine: String) async throws -> Bool {
        guard var m = messages[message.id], m.claimedBy == nil else { return false }
        m.claimedBy = machine; m.claimedAt = Date()
        try await save(message: m)
        return true
    }
    public func releaseClaim(message: TalkMessage) async throws {
        guard var m = messages[message.id] else { return }
        m.claimedBy = nil; m.claimedAt = nil
        try await save(message: m)
    }
    public func save(machine: TalkMachine) async throws { machines[machine.id] = machine; pending.machines.append(machine) }
    public func postAlert(thread: TalkThread, kind: TalkAlertKind, text: String) async throws {}
    public func delete(threadId: String) async throws {
        threads[threadId] = nil
        messages = messages.filter { $0.value.threadId != threadId }
        pending.deletedThreadIds.append(threadId)
    }
}
