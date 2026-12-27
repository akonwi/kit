import XCTest

/// Opens sessions and selects text from a message. By default this runs
/// directly against the in-memory `sessions` scenario with no pairing or live
/// server. Set `KIT_SESSION_TITLES` (e.g. via `script/test_sessions.sh`) to
/// run the same flow against a paired live server.
final class SessionsUITests: XCTestCase {
    private static let scenarioTitles = ["Fix SSE reconnect", "Release notes"]

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch() -> (app: XCUIApplication, titles: [String]) {
        if let envTitles = ProcessInfo.processInfo.environment["KIT_SESSION_TITLES"], !envTitles.isEmpty {
            return (XCUIApplication.withoutDrafts(), envTitles.split(separator: "|").map(String.init))
        }
        return (XCUIApplication.withScenario("sessions"), Self.scenarioTitles)
    }

    @MainActor
    func testSessionsListOpensATranscript() throws {
        let (app, titles) = launch()
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        attach(app, "Sessions")

        for title in titles {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15), "\(title) is listed")
            row.tap()
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 15), "\(title) opens")
            XCTAssertTrue(app.staticTexts.matching(identifier: "prose").firstMatch.waitForExistence(timeout: 10),
                          "\(title) shows transcript prose")
            attach(app, title)
            app.navigationBars.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 10))
        }
        attach(app, "Sessions after reading")
    }

    /// A long press on a message offers Copy and Select Text, which opens the
    /// message to select part of it.
    @MainActor
    func testAMessageOpensToSelectText() throws {
        let (app, titles) = launch()
        let title = try XCTUnwrap(titles.first)
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "\(title) is listed")
        row.tap()
        XCTAssertTrue(app.buttons["session-menu"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts.matching(identifier: "prose").firstMatch.waitForExistence(timeout: 10))

        let message = app.staticTexts.matching(identifier: "prose").allElementsBoundByIndex.last { $0.isHittable }
        try XCTUnwrap(message, "Expected a message on screen").press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Copy"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Select Text"].exists)
        attach(app, "Message menu")
        app.buttons["Select Text"].tap()

        let body = app.textViews["select-text-body"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertFalse((body.value as? String ?? "").isEmpty)
        body.press(forDuration: 1.2)
        attach(app, "Select Text")
        app.buttons["Done"].tap()
        XCTAssertTrue(waitForAbsence(body, timeout: 5))
    }

    private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
