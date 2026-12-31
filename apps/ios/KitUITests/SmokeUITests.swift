import XCTest

/// Single-launch navigation smoke across the primary iOS screens:
/// Sessions -> Session -> Changes (Uncommitted + Branch) -> Scratchpad ->
/// Open File (Markdown preview) -> Subagent switcher -> Settings tab.
final class SmokeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testPrimaryScreensWireAndNavigateCleanly() throws {
        let app = XCUIApplication.withScenario("smoke")
        app.launch()

        // Sessions list -> Session transcript.
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Smoke session")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(app.buttons["session-menu"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts.matching(identifier: "prose").firstMatch.waitForExistence(timeout: 10))

        // Session -> Changes (Uncommitted + Branch switch) -> back.
        app.buttons["session-menu"].tap()
        let changes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Changes")).firstMatch
        XCTAssertTrue(changes.waitForExistence(timeout: 5))
        changes.tap()
        XCTAssertTrue(app.descendants(matching: .any)["changes-summary"].waitForExistence(timeout: 15))
        app.buttons["changes-target"].tap()
        let branch = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Branch")).firstMatch
        XCTAssertTrue(branch.waitForExistence(timeout: 5))
        branch.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sources/BranchFile.swift")).firstMatch.waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["session-menu"].waitForExistence(timeout: 10))

        // Session -> Scratchpad -> back.
        app.buttons["session-menu"].tap()
        let scratchpad = app.buttons["Scratchpad"]
        XCTAssertTrue(scratchpad.waitForExistence(timeout: 5))
        scratchpad.tap()
        XCTAssertTrue(app.textViews["scratchpad-editor"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["session-menu"].waitForExistence(timeout: 10))

        // Session -> Open File -> back.
        app.buttons["session-menu"].tap()
        let openFile = app.buttons["Open File…"]
        XCTAssertTrue(openFile.waitForExistence(timeout: 5))
        openFile.tap()
        let fileRow = app.buttons.matching(identifier: "open-file-row").matching(NSPredicate(format: "label == %@", "docs/pairing.md")).firstMatch
        XCTAssertTrue(fileRow.waitForExistence(timeout: 10))
        fileRow.tap()
        XCTAssertTrue(app.staticTexts["Pairing a device"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["session-menu"].waitForExistence(timeout: 10))

        // Subagent strip switch -> Agent -> back to Sessions -> Settings tab.
        let reviewer = app.buttons["agent-reviewer"]
        XCTAssertTrue(reviewer.waitForExistence(timeout: 5))
        reviewer.tap()
        XCTAssertTrue(app.descendants(matching: .any)["agent-bar"].waitForExistence(timeout: 5))
        app.buttons["agent-Agent"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["composer"].firstMatch.waitForExistence(timeout: 5))

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    /// A lazy row moving from Needs you into the filtered list used to
    /// keep the old question mark and accessibility label after answering.
    @MainActor
    func testAnsweredSessionRejoinsSelectedServerWithoutItsWaitingMark() {
        let app = XCUIApplication.withScenario("session-list")
        app.launch()
        let studio = app.buttons["studio"]
        XCTAssertTrue(studio.waitForExistence(timeout: 15))
        studio.tap()
        let waiting = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Pick a refresh focus, Needs you")).firstMatch
        XCTAssertTrue(waiting.waitForExistence(timeout: 10))
        waiting.tap()
        let decline = app.buttons["Not now"]
        XCTAssertTrue(decline.waitForExistence(timeout: 10))
        decline.tap()
        XCTAssertTrue(decline.waitForNonExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(studio.waitForExistence(timeout: 10))
        XCTAssertTrue(studio.isSelected)
        XCTAssertTrue(app.buttons["Pick a refresh focus, studio"].waitForExistence(timeout: 10))
        XCTAssertFalse(waiting.exists)
        XCTAssertFalse(app.staticTexts["Needs you"].exists)
        XCTAssertFalse(app.staticTexts["Other sessions"].exists)
    }
}
