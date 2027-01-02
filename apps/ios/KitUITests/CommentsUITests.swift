import XCTest

/// Verifies the touch line-number tap and drag selection handle on diff lines,
/// writing a range comment in the composer's place, and revealing it from its
/// composer chip. By default
/// runs against the `changes` scenario; set `KIT_COMMENTS_SESSION` (via
/// `script/test_comments.sh`) to run against a paired live server.
final class CommentsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testDragHandleSelectsRangeAndSavesComment() throws {
        let app: XCUIApplication
        if let title = ProcessInfo.processInfo.environment["KIT_COMMENTS_SESSION"], !title.isEmpty {
            app = openSession(XCUIApplication.withoutDrafts(), title: title)
        } else {
            app = openSession()
        }
        openChanges(app)

        // A message being written waits while a comment takes its place.
        let lines = app.descendants(matching: .any)["diff-lines"].firstMatch
        XCTAssertTrue(lines.waitForExistence(timeout: 15))
        let composer = app.descendants(matching: .any)["composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("Ship it")

        // Tap a line number to comment on it. ✕ gives the message back.
        let line = lines.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 14, dy: 50))
        line.tap()
        let field = app.descendants(matching: .any)["diff-comment-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        app.buttons["diff-comment-cancel"].tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Ship it")

        // Tap it again, then drag the handle down.
        line.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["dictate"].exists, "The mic shows while the comment is empty")
        let before = field.label
        let handle = app.descendants(matching: .any)["diff-selection-handle"]
        XCTAssertTrue(handle.exists)
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.2, thenDragTo: handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .withOffset(CGVector(dx: 0, dy: 40)))
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(field.label.hasPrefix("Comment on lines") || field.label.hasPrefix("Comment on removed lines"),
                      "Expected a range, got \(field.label) after \(before)")
        XCTAssertLessThan(handle.frame.maxY, field.frame.minY, "The selection stays above the composer")

        field.tap()
        field.typeText("Does this need a test?")
        app.buttons["diff-comment-save"].tap()
        XCTAssertTrue(waitForAbsence(field, timeout: 10))
        XCTAssertEqual(composer.value as? String, "Ship it")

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

    /// The keyboard comes up over the line being commented on, in a diff
    /// and in a file, and the line moves above the composer.
    @MainActor
    func testASelectedLineMovesAboveTheKeyboard() {
        let app = openSession()
        openChanges(app)
        let field = app.descendants(matching: .any)["diff-comment-field"]
        let handle = app.descendants(matching: .any)["diff-selection-handle"]
        // The last line of the second file.
        let lines = app.descendants(matching: .any).matching(identifier: "diff-lines").element(boundBy: 1)
        XCTAssertTrue(lines.waitForExistence(timeout: 15))
        lines.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 14, dy: lines.frame.height - 10)).tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntil { handle.frame.maxY <= field.frame.minY }, "\(handle.frame) under \(field.frame)")
        app.buttons["diff-comment-cancel"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.buttons["session-menu"].tap()
        app.buttons["Open File…"].tap()
        let row = app.buttons.matching(identifier: "open-file-row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let line = app.descendants(matching: .any)["Line 28"]
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        line.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 14, dy: 10)).tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.label, "Comment on line 28")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntil { handle.frame.maxY <= field.frame.minY }, "\(handle.frame) under \(field.frame)")
    }

    /// Ending a dictated comment saves it, as ending a dictated message
    /// sends it.
    @MainActor
    func testADictatedCommentIsSaved() {
        let app = openSession(transcript: "Say why")
        openChanges(app)
        let lines = app.descendants(matching: .any)["diff-lines"].firstMatch
        XCTAssertTrue(lines.waitForExistence(timeout: 15))
        lines.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 14, dy: 50)).tap()
        let mic = app.buttons["dictate"]
        XCTAssertTrue(app.descendants(matching: .any)["diff-comment-field"].waitForExistence(timeout: 5))
        mic.tap()
        XCTAssertTrue(app.staticTexts["dictation-timer"].waitForExistence(timeout: 10))
        mic.tap()
        let card = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "diff-comment-card", "Say why")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 15))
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

    /// Opens a session from the list, the `changes` scenario's by default.
    @MainActor
    private func openSession(_ app: XCUIApplication = .withScenario("changes"), title: String = "Changes flow",
                             transcript: String? = nil) -> XCUIApplication {
        if let transcript { app.launchEnvironment["KIT_DICTATION_TRANSCRIPT"] = transcript }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(title)")
        row.tap()
        return app
    }

    @MainActor
    private func openChanges(_ app: XCUIApplication) {
        let menu = app.buttons["session-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        menu.tap()
        let changes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Changes")).firstMatch
        XCTAssertTrue(changes.waitForExistence(timeout: 5))
        changes.tap()
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)],
                         timeout: timeout) == .completed
    }

    private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }
}
