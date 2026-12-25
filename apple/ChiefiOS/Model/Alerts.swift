import CloudKit
import Foundation
import KnifeKit
import Observation
import UIKit
import UserNotifications

/// The parts of iOS notifications the app uses, so tests and demos never ask for permission.
@MainActor
protocol NotificationCenterUse {
    func permission() async -> UNAuthorizationStatus
    func ask() async -> Bool
    func register()
    func setBadge(_ n: Int)
    func delivered() async -> [(id: String, info: [AnyHashable: Any])]
    func remove(_ ids: [String])
}

@MainActor
@Observable
final class Alerts {
    static let category = "CHIEF_ALERT"
    static let openAction = "CHIEF_OPEN"
    static let replyAction = "CHIEF_REPLY"

    private static let onKey = "alertsOn", askedKey = "alertsAsked"

    /// His setting; what iOS allows is `permission`.
    private(set) var isOn: Bool
    private(set) var permission: UNAuthorizationStatus = .notDetermined
    private(set) var problem: String?
    @ObservationIgnored private let center: NotificationCenterUse
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var badge = -1

    /// Tells iCloud to start or stop sending them.
    @ObservationIgnored var subscribe: (Bool) async throws -> Void = { _ in }

    init(center: NotificationCenterUse, defaults: UserDefaults = .standard) {
        self.center = center; self.defaults = defaults
        isOn = defaults.bool(forKey: Self.onKey)
    }

    var blocked: Bool { permission == .denied }

    func refreshPermission() async { permission = await center.permission() }

    /// Once, after his first request is in iCloud: the moment "tell me when it's done" makes sense.
    func askOnce() async {
        guard !defaults.bool(forKey: Self.askedKey), UIApplication.shared.applicationState == .active else { return }
        defaults.set(true, forKey: Self.askedKey)
        await turnOn()
    }

    func setOn(_ on: Bool) async {
        problem = nil
        defaults.set(true, forKey: Self.askedKey)
        if on { await turnOn() } else {
            isOn = false
            defaults.set(false, forKey: Self.onKey)
            do { try await subscribe(false) } catch { failed() }
        }
    }

    private func turnOn() async {
        let allowed = await center.ask()
        await refreshPermission()
        isOn = allowed
        defaults.set(allowed, forKey: Self.onKey)
        guard allowed else { return }
        do { try await subscribe(true) } catch { failed() }
    }

    private func failed() { problem = "iCloud isn’t answering, so this may not have changed yet. Try again in a moment." }

    func setBadge(_ n: Int) {
        guard n != badge else { return }
        badge = n
        center.setBadge(n)
    }

    func clear(threadId: String) async {
        let ids = await center.delivered().filter { Self.threadId(in: $0.info) == threadId }.map(\.id)
        if !ids.isEmpty { center.remove(ids) }
    }

    /// The thread a push is about: its `threadId` field when the subscription asks for it, else the alert's record name.
    nonisolated static func threadId(in info: [AnyHashable: Any]) -> String? {
        if let id = info["threadId"] as? String { return id }
        guard let n = CKNotification(fromRemoteNotificationDictionary: info) as? CKQueryNotification else { return nil }
        for key in ["threadId", "thread"] {
            if let id = n.recordFields?[key] as? String { return id }
        }
        return n.recordID.flatMap { threadId(inRecordName: $0.recordName) }
    }

    /// "alert-<thread uuid>" or "alert-<thread uuid>-…"
    nonisolated static func threadId(inRecordName name: String) -> String? {
        guard name.hasPrefix("alert-") else { return nil }
        let rest = String(name.dropFirst("alert-".count).prefix(36))
        return UUID(uuidString: rest) == nil ? nil : rest
    }

    static var categories: Set<UNNotificationCategory> {
        // No approve action, here or anywhere outside the app: approving needs Face ID on the exact text.
        [UNNotificationCategory(identifier: category, actions: [
            UNNotificationAction(identifier: openAction, title: "Open", options: [.foreground]),
            UNTextInputNotificationAction(identifier: replyAction, title: "Reply", options: [], textInputButtonTitle: "Send", textInputPlaceholder: "Your answer"),
        ], intentIdentifiers: [])]
    }
}

struct SystemNotifications: NotificationCenterUse {
    private var center: UNUserNotificationCenter { .current() }
    func permission() async -> UNAuthorizationStatus { await center.notificationSettings().authorizationStatus }
    func ask() async -> Bool { (try? await center.requestAuthorization(options: [.alert, .badge])) ?? false } // no sounds
    func register() { UIApplication.shared.registerForRemoteNotifications() }
    func setBadge(_ n: Int) { center.setBadgeCount(n) }
    func delivered() async -> [(id: String, info: [AnyHashable: Any])] {
        await center.deliveredNotifications().map { ($0.request.identifier, $0.request.content.userInfo) }
    }
    func remove(_ ids: [String]) { center.removeDeliveredNotifications(withIdentifiers: ids) }
}

/// Asks for nothing and shows nothing: tests and demos.
struct QuietNotifications: NotificationCenterUse {
    var allowed = true
    func permission() async -> UNAuthorizationStatus { allowed ? .authorized : .denied }
    func ask() async -> Bool { allowed }
    func register() {}
    func setBadge(_ n: Int) {}
    func delivered() async -> [(id: String, info: [AnyHashable: Any])] { [] }
    func remove(_ ids: [String]) {}
}
