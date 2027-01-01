import XCTest

/// Verifies the touch line-number tap and drag selection handle on diff lines,
/// saving a range comment and revealing it from its composer chip. By default
/// runs against the `changes` scenario; set `KIT_COMMENTS_SESSION` (via
/// `script/test_comments.sh`) to run against a paired live server.
final class CommentsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testDragHandleSelectsRangeAndSavesComment() throws {
        let app: XCUIApplication
        let title: String
        if let envTitle = ProcessInfo.processInfo.environment["KIT_COMMENTS_SESSION"], !envTitle.isEmpty {
            app = XCUIApplication.withoutDrafts()
            title = envTitle
        } else {
            app = XCUIApplication.withScenario("changes")
            title = "Changes flow"
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(title)")
        row.tap()

        let menu = app.buttons["session-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        menu.tap()
        let changes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Changes")).firstMatch
        XCTAssertTrue(changes.waitForExistence(timeout: 5))
        changes.tap()

        // Tap a line number to open the comment box, then drag the handle down.
        let lines = app.descendants(matching: .any)["diff-lines"].firstMatch
        XCTAssertTrue(lines.waitForExistence(timeout: 15))
        lines.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 14, dy: 50)).tap()
        let field = app.descendants(matching: .any)["diff-comment-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["diff-comment-save"].isEnabled)

        let before = commentTitle(app)
        let handle = app.descendants(matching: .any)["diff-selection-handle"]
        XCTAssertTrue(handle.exists)
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.2, thenDragTo: handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .withOffset(CGVector(dx: 0, dy: 40)))
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(commentTitle(app).hasPrefix("Comment on lines") || commentTitle(app).hasPrefix("Comment on removed lines"),
                      "Expected a range, got \(commentTitle(app)) after \(before)")

        field.tap()
        field.typeText("Does this need a test?")
        app.buttons["diff-comment-save"].tap()
        XCTAssertTrue(waitForAbsence(field, timeout: 10))

        let card = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "diff-comment-card", "Does this need a test?"
        )).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))

        // Navigate back and reopen Changes directly to the comment from its chip.
        let chip = app.buttons.matching(identifier: "comment-chip").firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(chip.waitForExistence(timeout: 5))
        chip.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(card.isHittable)
    }

    /// Annotate on a diagram's card opens it alone with picking already on,
    /// so the next tap picks a part to comment on.
    @MainActor
    func testAnnotateOnACardOpensTheDiagramReadyToPick() {
        let app = XCUIApplication.withScenario("diagram")
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Diagram flow")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let annotate = app.buttons["Annotate the diagram"]
        XCTAssertTrue(annotate.waitForExistence(timeout: 15))
        annotate.tap()
        XCTAssertTrue(app.buttons["mermaid-done"].waitForExistence(timeout: 10))
        // The part sits in the middle of the space under the title bar.
        let window = app.windows.firstMatch.frame
        let bar = app.navigationBars["Diagram"].frame
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: window.midX, dy: (bar.maxY + window.maxY) / 2)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["diagram-comment-field"].waitForExistence(timeout: 5))
    }

    private func commentTitle(_ app: XCUIApplication) -> String {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Comment on ")).firstMatch.label
    }

    private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }
}
