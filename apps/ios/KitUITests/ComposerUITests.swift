import XCTest

/// Verifies that scrolling up to read earlier messages holds the transcript's
/// position while a new reply streams in. By default runs against the
/// in-memory `composer` scenario; set `KIT_COMPOSER_SESSION` (via
/// `script/test_composer.sh`) to run against a paired live server.
final class ComposerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testReadingEarlierStaysPutWhileAReplyStreams() throws {
        let app: XCUIApplication
        let title: String
        if let envTitle = ProcessInfo.processInfo.environment["KIT_COMPOSER_SESSION"], !envTitle.isEmpty {
            app = XCUIApplication.withoutDrafts()
            title = envTitle
        } else {
            app = XCUIApplication.withScenario("composer")
            title = "Composer flow"
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(title)")
        row.tap()

        let composer = app.textFields["composer"].exists ? app.textFields["composer"] : app.textViews["composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 15))
        let action = app.buttons["composer-action"]
        let mark = String(Int(Date().timeIntervalSince1970) % 100_000)

        // Enough above it to scroll back through, then a short reply to
        // read back to.
        composer.tap()
        composer.typeText("Write a bulleted list of the numbers 1 to 30.")
        action.tap()
        XCTAssertTrue(waitFor(action, label: "Stop", timeout: 30), "Expected the list's turn to start")
        XCTAssertTrue(waitForIdle(app, timeout: 60), "Expected the list")
        composer.tap()
        composer.typeText("Reply with the single word anchor\(mark).")
        action.tap()
        let anchor = app.staticTexts.matching(NSPredicate(format: "label == %@", "anchor" + mark)).firstMatch
        XCTAssertTrue(anchor.waitForExistence(timeout: 60), "Expected the short reply")
        XCTAssertTrue(waitForIdle(app, timeout: 30), "Expected the first turn to end")

        let prompt = "Use bash to run `sleep 15`, then write a bulleted list of the numbers 1 to 40."
        composer.typeText(prompt)
        action.tap()
        XCTAssertTrue(waitFor(action, label: "Stop", timeout: 30), "Expected Stop while the turn runs")

        // Scroll back up a little, to the short reply, while the command runs.
        let message = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", prompt)).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        let start = message.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 120)),
                    withVelocity: .slow, thenHoldForDuration: 0.5)
        XCTAssertTrue(anchor.isHittable, "Expected the short reply in view")
        let top = anchor.frame.minY

        XCTAssertTrue(waitForIdle(app, timeout: 90), "Expected the turn to end")
        XCTAssertTrue(anchor.isHittable, "Expected the short reply still in view")
        XCTAssertEqual(anchor.frame.minY, top, accuracy: 2, "Expected the short reply where the reader left it")
    }

    private func waitFor(_ element: XCUIElement, label: String, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func waitForIdle(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
        app.buttons["dictate"].waitForExistence(timeout: timeout)
    }
}
