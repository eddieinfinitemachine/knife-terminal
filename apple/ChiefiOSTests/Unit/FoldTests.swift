import SwiftUI
import XCTest
@testable import Chief

/// The iPhone Duo folded (466 × 678, compact) and unfolded (669 × 951, regular): the same views, resized in place.
/// Nothing outside Xcode's own window can fold the simulator, so this hosts the real root view and changes its size.
@MainActor
final class FoldTests: XCTestCase {
    @MainActor private final class Phone {
        let store: ChiefStore
        let host: UIViewController
        let window: UIWindow
        static let folded = CGSize(width: 466, height: 678), open = CGSize(width: 669, height: 951)

        init(_ scene: DemoScene, dark: Bool = false) throws {
            store = scene.makeStore()
            host = UIHostingController(rootView: RootView().environment(store).environment(store.talk).environment(store.alerts))
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            window = UIWindow(windowScene: try XCTUnwrap(scenes.first))
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            window.rootViewController = host
            window.isHidden = false
        }

        func show(_ size: CGSize) async {
            host.traitOverrides.horizontalSizeClass = size.width > 600 ? .regular : .compact
            host.traitOverrides.verticalSizeClass = .regular
            window.frame = CGRect(origin: .zero, size: size)
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(700))
        }

        func shoot(_ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["CHIEF_SHOTS"] else { return }
            let png = UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try png.write(to: URL(fileURLWithPath: "\(folder)/duo-\(name).png"))
        }

        func find<V: UIView>(_ type: V.Type, where match: (V) -> Bool = { _ in true }) -> V? {
            var queue: [UIView] = [window]
            while !queue.isEmpty {
                let v = queue.removeFirst()
                if let hit = v as? V, match(hit) { return hit }
                queue += v.subviews
            }
            return nil
        }
        func close() { window.isHidden = true; window.rootViewController = nil }
    }

    func testARecordingGoesOnAcrossTheFold() async throws {
        let phone = try Phone(.recording)
        defer { phone.close() }
        await phone.show(Phone.folded)
        for _ in 0..<40 where phone.store.talk.phase != .listening { try await Task.sleep(for: .milliseconds(100)) }
        let start = try XCTUnwrap(phone.store.talk.startedAt)
        await phone.show(Phone.open)
        XCTAssertEqual(phone.store.talk.phase, .listening)
        XCTAssertEqual(phone.store.talk.startedAt, start)
        await phone.show(Phone.folded)
        XCTAssertEqual(phone.store.talk.phase, .listening)
        XCTAssertEqual(phone.store.talk.startedAt, start)
        await phone.store.talk.cancel()
    }

    func testHalfTypedWordsAndTheCaretStayAcrossTheFold() async throws {
        let phone = try Phone(.draft)
        defer { phone.close() }
        phone.window.makeKeyAndVisible()
        await phone.show(Phone.folded)
        let field = try XCTUnwrap(phone.find(UITextView.self) { $0.isEditable })
        field.becomeFirstResponder()
        field.selectedRange = NSRange(location: 9, length: 0)
        let words = phone.store.draft(.new)?.text
        await phone.show(Phone.open)
        XCTAssertTrue(phone.find(UITextView.self) { $0.isEditable } === field, "the same field, not a new one")
        XCTAssertEqual(field.selectedRange, NSRange(location: 9, length: 0))
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertEqual(phone.store.draft(.new)?.text, words)
    }

    func testShots() async throws {
        guard ProcessInfo.processInfo.environment["CHIEF_SHOTS"] != nil else { throw XCTSkip("set TEST_RUNNER_CHIEF_SHOTS to a folder") }
        for dark in [false, true] {
            for scene in DemoScene.allCases {
                let phone = try Phone(scene, dark: dark)
                await phone.show(Phone.folded)
                if scene == .recording { try await Task.sleep(for: .seconds(1)) }
                try phone.shoot("folded-\(dark ? "dark" : "light")-\(scene.rawValue)")
                await phone.show(Phone.open)
                try phone.shoot("open-\(dark ? "dark" : "light")-\(scene.rawValue)")
                await phone.store.talk.cancel()
                phone.close()
            }
        }
    }
}
