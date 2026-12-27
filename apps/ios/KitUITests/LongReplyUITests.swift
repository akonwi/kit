import XCTest

/// Sends two messages: the first reply is several screens long and shows from
/// its top, with its nested list items wrapped; the second fits, so the
/// transcript follows it to the end. Opened again between them, the session
/// starts at the long reply's top. By default runs directly against the
/// in-memory `long-reply` scenario with no pairing, server, or model. Set
/// `KIT_LONG_REPLY_SESSION` (via `script/test_long_reply.sh`) to run against a
/// paired live server.
final class LongReplyUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testALongReplyShowsFromItsTop() throws {
        let app: XCUIApplication
        let title: String
        if let envTitle = ProcessInfo.processInfo.environment["KIT_LONG_REPLY_SESSION"], !envTitle.isEmpty {
            app = XCUIApplication.withoutDrafts()
            title = envTitle
        } else {
            app = XCUIApplication.withScenario("long-reply")
            title = "Long reply demo"
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(title)")
        row.tap()

        // A long reply opens at its first line, just below the header.
        let run = String(Int(Date().timeIntervalSince1970))
        send(app, "Explain the reconnect fix, long form #\(run)")
        let top = text(app, "LONG-REPLY-TOP \(run)")
        XCTAssertTrue(top.waitForExistence(timeout: 60), "Expected the long reply")
        let header = app.navigationBars.firstMatch.frame.maxY
        let placed = waitFor(timeout: 5) { top.frame.minY >= header - 1 && top.frame.minY < app.frame.height * 0.4 }
        attach(app, "Long reply")
        expectWrapped(text(app, "NESTED-ITEM \(run)"))
        XCTAssertTrue(placed, "Expected the reply's top in view, near the top of the screen; it's at \(top.frame.minY)")
        // It stays there as the rows settle.
        sleep(2)
        XCTAssertGreaterThanOrEqual(top.frame.minY, header - 1, "The reply's top scrolled away")
        XCTAssertLessThan(top.frame.minY, app.frame.height * 0.4)

        // Opened again, now idle, the session starts at that reply's top too.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(top.waitForExistence(timeout: 15), "Expected the long reply on opening")
        let opened = waitFor(timeout: 5) { top.frame.minY >= header - 1 && top.frame.minY < app.frame.height * 0.4 }
        attach(app, "Reopened")
        XCTAssertTrue(opened, "Expected the reply's top in view on opening; it's at \(top.frame.minY)")
        expectWrapped(text(app, "NESTED-ITEM \(run)"))
        sleep(2)
        XCTAssertGreaterThanOrEqual(top.frame.minY, header - 1, "The reply's top scrolled away")

        // A reply that fits follows on to the end, as before.
        send(app, "Thanks, ship it #\(run)")
        let short = text(app, "SHORT-REPLY \(run)")
        XCTAssertTrue(short.waitForExistence(timeout: 60), "Expected the short reply")
        let composer = app.descendants(matching: .any)["composer"].firstMatch
        let shown = waitFor(timeout: 5) { short.isHittable && short.frame.maxY <= composer.frame.minY }
        attach(app, "Short reply")
        XCTAssertTrue(shown, "Expected the short reply in view above the composer")
    }

    @MainActor
    private func send(_ app: XCUIApplication, _ message: String) {
        let composer = app.descendants(matching: .any)["composer"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 15))
        composer.tap()
        composer.typeText(message)
        app.buttons["composer-action"].tap()
        // Drop the keyboard so the transcript has its full height.
        if app.keyboards.firstMatch.exists {
            app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    /// The reply that carries `marker`: the stand-in model repeats the
    /// message's #tag, so earlier runs' replies don't match.
    private func text(_ app: XCUIApplication, _ marker: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
    }

    /// A nested list item too long for one line wraps onto more instead of
    /// being cut with an ellipsis: its text is taller than one 24 pt line.
    private func expectWrapped(_ item: XCUIElement) {
        XCTAssertTrue(item.waitForExistence(timeout: 5), "Expected the nested item")
        XCTAssertGreaterThan(item.frame.height, 36, "Expected the nested item on two lines or more; it's \(item.frame.height) pt tall")
    }

    private func waitFor(timeout: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
