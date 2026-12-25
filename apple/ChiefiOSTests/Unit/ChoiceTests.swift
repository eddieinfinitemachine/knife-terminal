import KnifeKit
import XCTest
@testable import Chief

@MainActor
final class ChoiceTests: XCTestCase {
    func testWhichCloud() {
        func pick(_ a: [String], _ s: String?, sim: Bool, sealed: Bool = false) -> CloudChoice { .pick(arguments: a, setting: s, simulator: sim, sealed: sealed) }
        XCTAssertEqual(pick([], "auto", sim: true), .fake)
        XCTAssertEqual(pick([], "auto", sim: false), .real)
        XCTAssertEqual(pick([], nil, sim: true), .fake)
        XCTAssertEqual(pick([], "fake", sim: false), .fake)
        XCTAssertEqual(pick([], "real", sim: true), .real)
        XCTAssertEqual(pick(["-ChiefCloud", "fake"], "real", sim: false), .fake)
        XCTAssertEqual(pick(["-ChiefCloud", "real"], "auto", sim: true), .real)
        XCTAssertEqual(pick(["-ChiefCloud", "real"], "real", sim: false, sealed: true), .fake, "a demo or a test never reaches iCloud")
        XCTAssertEqual(ChiefStore.choice, .fake)
    }

    func testDemoScenes() throws {
        XCTAssertNil(DemoScene.parse(["app"]))
        XCTAssertNil(DemoScene.parse(["app", "-ChiefDemo"]))
        XCTAssertNil(DemoScene.parse(["app", "-ChiefDemo", "nope"]))
        for scene in DemoScene.allCases {
            XCTAssertEqual(DemoScene.parse(["app", "-ChiefDemo", scene.rawValue]), scene)
            let state = DemoData.state(for: scene, now: Date(), images: FileManager.default.temporaryDirectory)
            XCTAssertEqual(try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state)), state)
            for m in state.messages.values { XCTAssertNotNil(state.threads[m.threadId], m.id) }
        }
        let s = DemoData.state(for: .stalled, now: Date(), images: FileManager.default.temporaryDirectory)
        func status(_ id: String) -> TalkStatus { .of(s.threads[id]!, in: s, now: Date()) }
        XCTAssertEqual(status("question"), .question)
        XCTAssertEqual(status("approval"), .approval)
        XCTAssertEqual(status("working"), .working(mac: "MacBook"))
        XCTAssertEqual(status("stalled"), .asleep(mac: "MacBook"))
        XCTAssertEqual(status("result"), .done)
        XCTAssertEqual(status("icons"), .stopped)
    }

    func testWhichThreadAPushIsAbout() {
        let id = UUID().uuidString
        XCTAssertEqual(Alerts.threadId(inRecordName: "alert-\(id)"), id)
        XCTAssertEqual(Alerts.threadId(inRecordName: "alert-\(id)-17"), id)
        XCTAssertNil(Alerts.threadId(inRecordName: "alert-12"))
        XCTAssertNil(Alerts.threadId(inRecordName: "tab-\(id)"))
        XCTAssertEqual(Alerts.threadId(in: ["threadId": "x"]), "x")
        XCTAssertNil(Alerts.threadId(in: [:]))
    }

    func testForegroundAlerts() async {
        let now = Now().date
        let rig = Rig(state: waiting(asked("q", kind: .question, at: now - 5), now: now))
        await rig.store.alerts.setOn(true)
        rig.store.open(thread: "t")
        XCTAssertEqual(rig.store.presentation(forThread: "t"), [])
        XCTAssertEqual(rig.store.presentation(forThread: "other"), [.banner, .list])
        XCTAssertFalse(rig.store.presentation(forThread: "other").contains(.sound))
        await rig.store.alerts.setOn(false)
        XCTAssertEqual(rig.store.presentation(forThread: "other"), [])
    }
}
