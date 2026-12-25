import KnifeKit
import SwiftUI
import UIKit
import UserNotifications

@main
struct ChiefApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    private let store = ChiefStore.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(store.talk)
                .environment(store.alerts)
                .task(id: phase) { if phase == .active { await store.runWhileActive() } }
                .onChange(of: phase) { _, now in if now == .background { Task { await store.leave() } } }
        }
    }
}

extension ChiefStore {
    /// The app's one store, made for this run: real, simulator, demo or test.
    static let testing = NSClassFromString("XCTestCase") != nil
    static let demo: Bool = {
        #if DEBUG
        return DemoScene.current != nil
        #else
        return false
        #endif
    }()
    static let choice = CloudChoice.current(sealed: testing || demo)

    static let shared: ChiefStore = {
        #if DEBUG
        if let scene = DemoScene.current { return scene.makeStore() }
        #endif
        let store = ChiefStore(cloud: choice.make(),
                               disk: testing ? Disk(folder: FileManager.default.temporaryDirectory.appendingPathComponent("ChiefTestHost")) : .standard,
                               capture: MicCapture(), gate: DeviceGate(),
                               alerts: Alerts(center: testing ? QuietNotifications() : SystemNotifications()))
        if !testing {
            store.watchNetwork()
            Task { await store.talk.prepare() } // the speech model, so the first recording doesn't wait for it
        }
        return store
    }()
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories(Alerts.categories)
        // Silent pushes only refresh; they need no permission. What he sees is asked for after his first request.
        if ChiefStore.choice == .real { application.registerForRemoteNotifications() }
        return true
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification info: [AnyHashable: Any],
                     fetchCompletionHandler done: @escaping (UIBackgroundFetchResult) -> Void) {
        Task {
            await ChiefStore.shared.flush()
            done(await ChiefStore.shared.refresh() ? .newData : .noData)
        }
    }

    /// Nothing drops down over the thread it is about.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        let store = ChiefStore.shared
        done(store.presentation(forThread: Alerts.threadId(in: notification.request.content.userInfo)))
        Task { await store.refresh() }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let id = Alerts.threadId(in: response.notification.request.content.userInfo)
        let action = response.actionIdentifier
        let words = action == Alerts.replyAction ? (response as? UNTextInputNotificationResponse)?.userText : nil
        Task {
            if let id, let words { await ChiefStore.shared.reply(words, threadId: id) }
            else if action != UNNotificationDismissActionIdentifier { await ChiefStore.shared.openFromAlert(id) }
            done()
        }
    }
}
