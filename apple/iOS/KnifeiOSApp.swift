import SwiftUI
import UIKit
import CloudKit
import UserNotifications
import KnifeKit

@main
struct KnifeiOSApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) var pushDelegate
    @StateObject private var store = MirrorStore.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(nil)
        }
    }
}

final class PushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        if !DemoData.enabled {
            // Silent CloudKit pushes keep the mirror fresh and need no permission;
            // only request visible notification authorization when the user opted in.
            if UserDefaults.standard.bool(forKey: MirrorStore.alertsKey) {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
            }
            application.registerForRemoteNotifications()
        }
        return true
    }

    // Share invitations (collaborative mode) arrive through the window scene.
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let cfg = UISceneConfiguration(name: nil, sessionRole: session.role)
        cfg.delegateClass = ShareSceneDelegate.self
        return cfg
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
            await MirrorStore.shared.refresh()
            completionHandler(.newData)
        }
    }

    // tapping a push opens its session
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let n = CKNotification(fromRemoteNotificationDictionary: response.notification.request.content.userInfo) as? CKQueryNotification
        if let id = (n?.recordID?.recordName.split(separator: "-").last).flatMap({ Int($0) }), id > 63 { // "alert-<tab id>"; 0…63 has no tab
            Task { @MainActor in MirrorStore.shared.openRequest = "tab-\(id)" }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(UserDefaults.standard.bool(forKey: MirrorStore.alertsKey) ? [.banner, .sound] : [])
    }
}

final class ShareSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let m = options.cloudKitShareMetadata { MirrorStore.shared.accept(m) }
    }
    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        MirrorStore.shared.accept(metadata)
    }
}

struct RootView: View {
    @EnvironmentObject var store: MirrorStore
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var palette: KnifePalette { .resolve(scheme, contrast: contrast) }

    var body: some View {
        Group {
            if store.iCloudAvailable || !store.tabs.isEmpty {
                SessionListView()
            } else {
                ContentUnavailableView {
                    Label("iCloud Required", systemImage: "icloud.slash")
                        .font(ui(20, bold: true, relativeTo: .title3))
                        .foregroundStyle(palette.inkStrong)
                } description: {
                    Text("Sign in to iCloud in Settings to mirror your Mac's Knife Terminal sessions.")
                        .font(ui(15, relativeTo: .body))
                        .foregroundStyle(palette.inkSecondary)
                } actions: {
                    VStack(spacing: 12) {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Text("Open Settings")
                                .font(ui(15, bold: true, relativeTo: .body))
                                .foregroundStyle(palette.canvas)
                                .frame(minWidth: 160, minHeight: 36)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)

                        Button {
                            Task { await store.refresh() }
                        } label: {
                            Text("Check Again")
                                .font(ui(15, relativeTo: .body))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(palette.accent)
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.canvas.ignoresSafeArea())
            }
        }
        .task { await store.startup() }
        .onOpenURL { url in // the widget: knife://tab/<record name> opens the tab that is waiting
            if url.scheme == "knife", url.host == "tab" { store.openRequest = url.lastPathComponent }
        }
        // Pushes are best-effort (iOS throttles silent ones and drops them in Low Power Mode),
        // so while active we poll incrementally with the change token.
        .task(id: phase) {
            guard phase == .active else { return }
            if !DemoData.enabled { CloudSync.log("foreground") }
            while !Task.isCancelled {
                await store.refresh()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }
}
