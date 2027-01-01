import XCTest

/// Signs in to an MCP server from its request, through the system's sign-in
/// sheet. It needs a live server and a page to sign in on, so it runs only
/// from `script/test_sign_in.sh`, which sets `KIT_SIGN_IN_SESSION`.
final class SignInUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testSigningInContinuesTheWaitingCall() throws {
        guard let title = ProcessInfo.processInfo.environment["KIT_SIGN_IN_SESSION"], !title.isEmpty else {
            throw XCTSkip("Run script/test_sign_in.sh")
        }
        let app = XCUIApplication.withoutDrafts()
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(title)")
        row.tap()
        let composer = app.textFields["composer"].exists ? app.textFields["composer"] : app.textViews["composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 15))
        composer.tap()
        composer.typeText("Please look it up.")
        app.buttons["composer-action"].tap()

        let dock = app.descendants(matching: .any)["interaction-dock"]
        XCTAssertTrue(dock.waitForExistence(timeout: 30), "Expected the sign-in request")
        XCTAssertTrue(dock.staticTexts["Authorize the docs MCP server"].exists)
        XCTAssertTrue(dock.staticTexts["Approve access in the browser to return to Kit."].exists)
        attach("1 Request")

        // Closing the page leaves the request to continue.
        openPage(app, from: dock.buttons["Continue"])
        attach("2 Page")
        let close = app.buttons.matching(NSPredicate(format: "label IN {'Cancel', 'Close', 'Done'}")).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5), app.debugDescription)
        close.tap()
        XCTAssertTrue(dock.buttons["Continue"].waitForExistence(timeout: 10))
        XCTAssertTrue(wait(for: dock.buttons["Continue"], "isEnabled == true AND isHittable == true"))

        // A refusal says so, and can be tried again.
        openPage(app, from: dock.buttons["Continue"])
        app.webViews.links["Refuse access"].tap()
        XCTAssertTrue(dock.staticTexts["The sign-in wasn’t approved."].waitForExistence(timeout: 10))
        XCTAssertTrue(wait(for: dock.buttons["Try Again"], "isEnabled == true AND isHittable == true"))
        attach("3 Refused")

        openPage(app, from: dock.buttons["Try Again"])
        app.webViews.links["Approve access"].tap()
        XCTAssertTrue(app.staticTexts["Signed in and looked up."].waitForExistence(timeout: 30), "Expected the waiting call to finish")
        XCTAssertTrue(wait(for: dock, "exists == false"))
        XCTAssertFalse(app.webViews.firstMatch.exists, "The page closes by itself")
        attach("4 Signed in")
    }

    /// Opens the sign-in page, agreeing to the system's question about it.
    @MainActor
    private func openPage(_ app: XCUIApplication, from button: XCUIElement) {
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        let question = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 10), "Expected the system to ask about the site")
        question.buttons["Continue"].tap()
        XCTAssertTrue(app.webViews.links["Approve access"].waitForExistence(timeout: 20), "Expected the sign-in page")
    }

    @MainActor
    private func wait(for element: XCUIElement, _ condition: String) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: condition), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: 15) == .completed
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
