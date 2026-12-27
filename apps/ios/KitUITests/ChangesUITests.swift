import XCTest

/// Opens Changes from the session menu in a session whose folder is a git
/// repository with uncommitted changes on a branch ahead of its base, on the
/// paired server of an isolated Kit home. It reads the diff, folds a file,
/// wraps lines, and switches to Branch and back. Run by
/// script/test_changes.sh, which names the session, a file the uncommitted
/// changes touch, and a file the branch's commits touch.
final class ChangesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testChanges() throws {
        let environment = ProcessInfo.processInfo.environment
        let app: XCUIApplication
        let title: String
        let file: String
        let branchFile: String
        if let envTitle = environment["KIT_CHANGES_SESSION"], !envTitle.isEmpty,
           let envFile = environment["KIT_CHANGES_FILE"], !envFile.isEmpty,
           let envBranchFile = environment["KIT_CHANGES_BRANCH_FILE"], !envBranchFile.isEmpty {
            app = XCUIApplication.withoutDrafts()
            title = envTitle
            file = envFile
            branchFile = envBranchFile
        } else {
            app = XCUIApplication.withScenario("changes")
            title = "Changes flow"
            file = "README.md"
            branchFile = "Sources/BranchFile.swift"
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(title)")
        row.tap()

        // The menu counts the changes before they open.
        let menu = app.buttons["session-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        menu.tap()
        let changes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Changes")).firstMatch
        XCTAssertTrue(changes.waitForExistence(timeout: 5))
        attach(app, "Menu")
        XCTAssertTrue(waitFor(changes, labelContaining: "files", timeout: 10), "Expected a file count, got \(changes.label)")
        changes.tap()

        // Uncommitted changes, every file in one scroll.
        XCTAssertTrue(app.descendants(matching: .any)["changes-summary"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.buttons["changes-target"].label, "Compare: Uncommitted")
        let header = fileHeader(app, file)
        XCTAssertTrue(header.waitForExistence(timeout: 10), "Expected \(file) in the changes")
        XCTAssertTrue(app.descendants(matching: .any)["diff-lines"].firstMatch.waitForExistence(timeout: 10))
        attach(app, "Uncommitted")

        // A tap on a file's header folds it, and another opens it.
        header.tap()
        XCTAssertTrue(waitFor(fileHeader(app, file), labelContaining: "folded", timeout: 5))
        attach(app, "Folded")
        fileHeader(app, file).tap()
        XCTAssertTrue(waitForAbsence(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", file, "folded")).firstMatch, timeout: 5))

        // Wrap lines, then back.
        let changesMenu = app.buttons["changes-menu"].exists ? app.buttons["changes-menu"] : app.buttons["Changes options"]
        changesMenu.tap()
        let wrap = app.switches["Wrap lines"].exists ? app.switches["Wrap lines"] : app.buttons["Wrap lines"]
        XCTAssertTrue(wrap.waitForExistence(timeout: 5))
        wrap.tap()
        attach(app, "Wrapped")
        changesMenu.tap()
        (app.switches["Wrap lines"].exists ? app.switches["Wrap lines"] : app.buttons["Wrap lines"]).tap()

        // Branch, from the pill's menu.
        app.buttons["changes-target"].tap()
        let branch = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Branch")).firstMatch
        XCTAssertTrue(branch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Uncommitted")).firstMatch.exists)
        attach(app, "Target menu")
        XCTAssertTrue(branch.isEnabled, "Expected a base branch to compare with")
        branch.tap()
        XCTAssertTrue(waitFor(app.buttons["changes-target"], labelContaining: "Compare: Branch", timeout: 5))
        let committed = fileHeader(app, branchFile)
        XCTAssertTrue(committed.waitForExistence(timeout: 10), "Expected \(branchFile) in the branch's changes")
        attach(app, "Branch")

        // Back to uncommitted, so the next run starts there.
        app.buttons["changes-target"].tap()
        let uncommitted = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Uncommitted")).firstMatch
        XCTAssertTrue(uncommitted.waitForExistence(timeout: 5))
        // The menu checks the shown target.
        let checked = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND selected == true", "Branch")).firstMatch
        XCTAssertTrue(checked.waitForExistence(timeout: 5), "Expected Branch to be checked")
        attach(app, "Target menu on Branch")
        uncommitted.tap()
        XCTAssertTrue(waitFor(app.buttons["changes-target"], labelContaining: "Compare: Uncommitted", timeout: 5))
        XCTAssertTrue(fileHeader(app, file).waitForExistence(timeout: 10))

        // Back to the session, whose composer stays live.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "placeholderValue == %@", "Ask Kit…")).firstMatch.waitForExistence(timeout: 5)
            || app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Ask Kit…")).firstMatch.exists)
    }

    private func fileHeader(_ app: XCUIApplication, _ path: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", "diff-file", path)).firstMatch
    }

    private func waitFor(_ element: XCUIElement, labelContaining text: String, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@", text)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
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
