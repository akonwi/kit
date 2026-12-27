import XCTest

/// Verifies the touch gestures on the composer's dictation button (state
/// machine, silence, permission denial, scratchpad pill, and draft persistence
/// are covered in `DictationTests` and `SessionDictationTests`). By default
/// runs against the `changes` scenario; set `KIT_DICTATION_SESSION` (via
/// `script/test_dictation.sh`) to run against a paired live server.
final class DictationUITests: XCTestCase {
    static let heard = "Run the reconnect test 20 times in a row"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func open(transcript: String = heard, control: String = "hold") -> XCUIApplication {
        let envSession = ProcessInfo.processInfo.environment["KIT_DICTATION_SESSION"]
        let useScenario = envSession?.isEmpty ?? true
        let title = useScenario ? "Changes flow" : envSession!

        let app = useScenario ? XCUIApplication.withScenario("changes") : XCUIApplication()
        app.composerControl(control)
        app.launchEnvironment["KIT_FORGET_DRAFTS"] = "1"
        app.launchEnvironment["KIT_DICTATION_TRANSCRIPT"] = transcript
        app.launchEnvironment["KIT_DICTATION_DELAY"] = "1.5"
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(title)")
        row.tap()
        return app
    }

    private func composer(_ app: XCUIApplication) -> XCUIElement {
        app.textFields["composer"].exists ? app.textFields["composer"] : app.textViews["composer"]
    }

    @MainActor
    func testSlidingLeftCancelsAHold() throws {
        let app = open(control: "split")
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        let start = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 2, thenDragTo: start.withOffset(CGVector(dx: -150, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 2)
        XCTAssertTrue(composer(app).waitForExistence(timeout: 5))
        XCTAssertEqual(mic.label, "Dictate")
        let value = composer(app).value as? String ?? ""
        XCTAssertTrue(value.isEmpty || value == "Ask Kit…", "Nothing goes in the draft")
        XCTAssertFalse(app.staticTexts["dictation-transcribing"].exists)
    }

    @MainActor
    func testAHoldSendsWhenLetGo() throws {
        let heard = "Check the reconnect path \(Int(Date().timeIntervalSince1970) % 100_000)"
        let app = open(transcript: heard, control: "split")
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        mic.press(forDuration: 3)
        XCTAssertTrue(app.staticTexts["dictation-transcribing"].waitForExistence(timeout: 5))
        let sent = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", heard)).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 15), "Expected the dictated message in the transcript")
    }

    /// In the hold style, pressing and holding the mic opens the menu instead
    /// of recording.
    @MainActor
    func testHoldingTheMicOpensTheMenu() throws {
        let app = open(control: "hold")
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["composer-more"].exists, "The hold style has one button")
        mic.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Photo Library"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Choose File"].exists)
        XCTAssertTrue(app.buttons["Commands"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["dictation-strip"].exists, "A hold doesn't record")
    }
}
