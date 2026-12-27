import XCTest

/// Verifies uninterrupted `!command` typing during the UIKit/SwiftUI shell-chip
/// mode transition (unit tests cannot reproduce `UITextView` dropping keystrokes
/// across focus/mode handoff). By default runs against the `shell` scenario;
/// set `KIT_SHELL_SESSION` (via `script/test_shell.sh`) to run against a paired
/// live server.
final class ShellUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Keep the entire prefix and command in one typing operation: waiting for
    /// the chip here would hide dropped keystrokes during the mode transition.
    @MainActor
    func testUninterruptedBangCommandPreservesExactText() throws {
        let app: XCUIApplication
        let title: String
        if let envTitle = ProcessInfo.processInfo.environment["KIT_SHELL_SESSION"] {
            XCTAssertFalse(envTitle.isEmpty, "KIT_SHELL_SESSION must name a session")
            app = XCUIApplication.withoutDrafts()
            title = envTitle
        } else {
            app = XCUIApplication.withScenario("shell")
            title = "Shell flow"
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(title)")
        row.tap()

        let composer = app.descendants(matching: .any)["composer"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 15))
        composer.tap()
        composer.typeText("!echo hidden-from-agent")
        XCTAssertTrue(app.buttons["shell-chip"].waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "echo hidden-from-agent")
    }
}
