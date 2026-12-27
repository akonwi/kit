import XCTest

/// The Settings tab chooses the composer's send button style. Runs directly
/// against the in-memory `sessions` scenario with no pairing or live server.
final class SettingsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheSendButtonStyleIsChosenInSettings() throws {
        let app = XCUIApplication.withScenario("sessions")
        app.launch()
        let tab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let hold = app.buttons["Press and Hold"]
        let split = app.buttons["Split Button"]
        XCTAssertTrue(hold.waitForExistence(timeout: 5))
        XCTAssertTrue(split.exists)
        XCTAssertTrue(hold.isSelected, "Press and Hold is the default")
        XCTAssertTrue(app.staticTexts["Press and hold the send button for attachments and commands."].exists)
        attach(app, "Press and Hold")

        split.tap()
        XCTAssertTrue(split.isSelected)
        XCTAssertTrue(app.staticTexts["Tap the arrow beside the send button for attachments and commands."].exists)
        attach(app, "Split Button")

        hold.tap()
        XCTAssertTrue(hold.isSelected)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
