import XCTest

/// Reads a plugin confirmation that is longer and wider than the dock: the
/// whole title, a command and a table that scroll sideways, and the message's
/// last line, then verifies the native sheet can be dismissed and expanded,
/// then declines. By default runs directly against the in-memory
/// `dock-overflow` scenario with no pairing or live server. Set
/// `KIT_DOCK_SESSION` (via `script/test_dock_overflow.sh`) to run against a
/// paired live server.
final class DockOverflowUITests: XCTestCase {
    private let title = "Deploy the release branch to production, run the database migrations, "
        + "and restart every worker in all three regions?"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testDockShowsAllOfALongRequest() throws {
        let app: XCUIApplication
        let session: String
        if let envSession = ProcessInfo.processInfo.environment["KIT_DOCK_SESSION"], !envSession.isEmpty {
            app = XCUIApplication.withoutDrafts()
            session = envSession
        } else {
            app = XCUIApplication.withScenario("dock-overflow")
            session = "Dock overflow"
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", session)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(session)")
        row.tap()

        let dock = app.descendants(matching: .any)["interaction-dock"]
        XCTAssertTrue(dock.waitForExistence(timeout: 30), "Expected the plugin's confirmation in the dock")
        attach(app, "Dock")

        // The title wraps in full across the dock, with the plugin below it.
        let heading = dock.staticTexts[title]
        XCTAssertTrue(heading.exists)
        XCTAssertTrue(heading.isHittable, "The sheet heading must be reachable")
        XCTAssertGreaterThan(heading.frame.height, 3 * 20, "Expected the title on more than three lines")
        XCTAssertGreaterThanOrEqual(heading.frame.minX, dock.frame.minX)
        XCTAssertLessThanOrEqual(heading.frame.maxX, dock.frame.maxX)
        let plugin = dock.staticTexts["dock-overflow"]
        XCTAssertTrue(plugin.exists)
        XCTAssertGreaterThanOrEqual(plugin.frame.minY, heading.frame.maxY - 1)

        // Verify the top of the dock actually receives a gesture.
        let collapse = dock.buttons["collapse-dock"]
        XCTAssertTrue(collapse.isHittable)
        collapse.tap()
        let pill = app.descendants(matching: .any)["interaction-dock-collapsed"]
        XCTAssertTrue(pill.waitForExistence(timeout: 5), "Expected the collapse button to fold the dock")
        pill.buttons["expand-dock"].tap()
        XCTAssertTrue(dock.waitForExistence(timeout: 5))

        let detail = app.scrollViews["interaction-dock-viewport"]
        XCTAssertTrue(detail.exists)
        let mediumTop = detail.frame.minY

        // Drag the system grabber, outside the scrollable request content.
        dragGrabber(app, viewport: detail, by: 320)
        XCTAssertTrue(pill.waitForExistence(timeout: 5), "Swiping down must leave the request pending")
        pill.buttons["expand-dock"].tap()
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        dragGrabber(app, viewport: detail, by: -320)
        XCTAssertLessThan(detail.frame.minY, mediumTop - 100, "The sheet should expand to its large detent")

        // The command runs off the side and scrolls to its end.
        let command = dock.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "kubectl")).firstMatch
        XCTAssertTrue(command.exists)
        XCTAssertGreaterThan(command.frame.maxX, detail.frame.maxX, "Expected the command wider than the dock")
        scroll(app, detail, until: { command.frame.midY >= detail.frame.minY && command.frame.midY <= detail.frame.maxY - 10 })
        let commandStart = command.frame.minX
        swipeSideways(app, in: detail, at: command.frame.midY)
        XCTAssertLessThan(command.frame.minX, commandStart - 100, "Expected the command to scroll sideways")
        attach(app, "Command scrolled")

        // So does the table, once it's scrolled into view.
        let cell = dock.staticTexts["production-ap-southeast-2-blue"]
        scroll(app, detail, until: { cell.frame.minY >= detail.frame.minY && cell.frame.maxY <= detail.frame.maxY })
        let downtime = dock.staticTexts["about 30 seconds"]
        let downtimeStart = downtime.frame.minX
        swipeSideways(app, in: detail, at: cell.frame.midY)
        XCTAssertLessThan(downtime.frame.minX, downtimeStart - 20, "Expected the table to scroll sideways")
        attach(app, "Table scrolled")

        // The message reads to its last line with the response buttons still visible.
        XCTAssertTrue(dock.buttons["Not now"].isHittable)
        let last = dock.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Line 1 of a long note")).firstMatch
        scroll(app, detail, until: { last.exists && last.frame.maxY <= detail.frame.maxY + 1 })
        XCTAssertTrue(last.label.hasSuffix("The last line of the message."))
        attach(app, "End")

        // Decline it, and any left by an earlier run that stopped before answering.
        for _ in 0..<5 where dock.exists {
            let decline = dock.buttons["Not now"]
            scroll(app, detail, until: { decline.isHittable })
            decline.tap()
            _ = waitForAbsence(dock, timeout: 5)
        }
        XCTAssertTrue(waitForAbsence(dock, timeout: 30), "Expected the dock to leave")
        let composer = app.textFields["composer"].exists ? app.textFields["composer"] : app.textViews["composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
    }

    @MainActor
    private func dragGrabber(_ app: XCUIApplication, viewport: XCUIElement, by delta: CGFloat) {
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: viewport.frame.midX, dy: viewport.frame.minY - 6))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: delta)))
    }

    /// Drags right to left across `area` at the height `y`.
    @MainActor
    private func swipeSideways(_ app: XCUIApplication, in area: XCUIElement, at y: CGFloat) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: area.frame.maxX - 30, dy: y))
        start.press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: area.frame.minX + 30, dy: y)))
    }

    /// Drags `area` up a third of its height at a time until `done`.
    @MainActor
    private func scroll(_ app: XCUIApplication, _ area: XCUIElement, until done: () -> Bool) {
        // Keep vertical gestures in the dock padding, clear of code and tables.
        for _ in 0..<20 {
            if done() { return }
            let start = area.coordinate(withNormalizedOffset: CGVector(dx: 0.035, dy: 0.7))
            let end = area.coordinate(withNormalizedOffset: CGVector(dx: 0.035, dy: 0.37))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTAssertTrue(done(), "Expected to scroll far enough")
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
