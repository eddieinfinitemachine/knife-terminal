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
                               capture: MicCapture(), gate: DeviceGate())
        if !testing {
            store.watchNetwork()
            Task { await store.talk.prepare() } // the speech model, so the first recording doesn't wait for it
        }
        return store
    }()
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        guard !ChiefStore.testing, !ChiefStore.demo else { return true }
        // No notifications of any kind. Knife shares this iCloud container, so its pushes would show up here too.
        application.unregisterForRemoteNotifications()
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.setBadgeCount(0)
        return true
    }
}
