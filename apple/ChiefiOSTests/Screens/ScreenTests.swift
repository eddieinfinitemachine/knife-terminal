import XCTest

/// Every demo scene as a PNG (TEST_RUNNER_CHIEF_SHOTS=<folder>, TEST_RUNNER_CHIEF_LOOKS=light,big,landscape;
/// for dark, run `simctl ui <id> appearance dark` first and call the look dark), and the taps that matter driven through the real views. All on invented data: see ChiefiOS/Demo.
@MainActor
final class ScreenTests: XCTestCase {
    private let scenes = ["empty", "home", "recording", "sending", "draft", "nowords", "threads", "working", "question", "approval", "result", "stalled", "failed", "offline"]

    override func setUp() async throws { continueAfterFailure = false }

    private func launch(_ scene: String, big: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ChiefDemo", scene]
        if big { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        return app
    }

    func testShots() throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["CHIEF_SHOTS"] else { throw XCTSkip("set TEST_RUNNER_CHIEF_SHOTS to a folder") }
        let name = env["CHIEF_DEVICE"] ?? "phone"
        let only = env["CHIEF_SCENES"]?.split(separator: ",").map(String.init) ?? scenes
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for look in (env["CHIEF_LOOKS"] ?? "light,dark,big").split(separator: ",").map(String.init) {
            XCUIDevice.shared.orientation = look.contains("landscape") ? .landscapeLeft : .portrait
            for scene in only {
                let app = launch(scene, big: look.contains("big"))
                _ = app.wait(for: .runningForeground, timeout: 10)
                Thread.sleep(forTimeInterval: 1.5)
                try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(folder)/\(name)-\(look)-\(scene).png"))
                if scene == "approval", look.contains("big") || look.contains("landscape") { // a long card, further down
                    app.swipeUp()
                    try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(folder)/\(name)-\(look)-\(scene)-end.png"))
                }
                app.terminate()
            }
        }
        XCUIDevice.shared.orientation = .portrait
    }

    private func record(_ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)["record"].firstMatch }

    func testTapToTalkThenUndoFixAndSend() {
        let app = launch("home")
        XCTAssertTrue(record(app).waitForExistence(timeout: 10))
        record(app).tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5), "still listening after a tap")
        record(app).tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5))
        app.buttons["Undo"].tap()
        let field = app.descendants(matching: .any)["draft"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue((field.value as? String ?? "").contains("coach screen"))
        app.buttons["Send"].tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Sent. Waiting for a Mac."].waitForExistence(timeout: 12))
    }

    func testHoldToTalkSendsWhenLetGo() {
        let app = launch("home")
        XCTAssertTrue(record(app).waitForExistence(timeout: 10))
        record(app).press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5))
    }

    func testThreadsOpenArchiveUndo() {
        let app = launch("home")
        app.buttons["Threads"].firstMatch.tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Which plants need shade'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.swipeLeft()
        if app.buttons["Archive"].waitForExistence(timeout: 2) { app.buttons["Archive"].tap() }
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5))
        app.buttons["Undo"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.staticTexts["Four: the ferns, both hostas and the hydrangea by the wall."].waitForExistence(timeout: 5))
        app.buttons["New"].firstMatch.tap()
        XCTAssertTrue(record(app).waitForExistence(timeout: 5))
    }

    func testAnswerAQuestionAndSwitchAgent() {
        let app = launch("question")
        XCTAssertTrue(app.buttons["Drop it"].waitForExistence(timeout: 10))
        app.buttons["Drop it"].tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5))
        app.buttons["Undo"].tap()
        XCTAssertTrue(app.buttons["Drop it"].waitForExistence(timeout: 5))
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'trail-notes · Claude'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["Codex"].waitForExistence(timeout: 5))
        app.buttons["Codex"].tap()
        app.buttons["Switch"].tap()
        XCTAssertTrue(app.staticTexts["You switched this to Codex"].waitForExistence(timeout: 5))
    }

    func testApprovalShowsEverythingThenApproves() {
        let app = launch("approval")
        let exact = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'bookings@club.example' AND label CONTAINS 'Thank you'")).firstMatch
        XCTAssertTrue(exact.waitForExistence(timeout: 10), "the whole text, first line to last")
        XCTAssertTrue(app.buttons["Don’t Send"].exists)
        app.buttons["Send Email"].tap()
        XCTAssertTrue(app.staticTexts["You approved sending this"].waitForExistence(timeout: 5))
    }
}
