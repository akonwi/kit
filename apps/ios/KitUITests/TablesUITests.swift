import XCTest

/// Opens CSV and TSV files from Open File in a session on the paired server
/// of an isolated Kit home: a short CSV shows as a table numbered from its
/// first row, a wide TSV as a table with its row count, and a CSV that
/// won't parse as its lines under the reason. Run by script/test_tables.sh,
/// whose session's folder is made by fixtures/make_tables_demo.py.
final class TablesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testOpenTables() throws {
        let app: XCUIApplication
        let title: String
        if let envTitle = ProcessInfo.processInfo.environment["KIT_TABLES_SESSION"], !envTitle.isEmpty {
            app = XCUIApplication.withoutDrafts()
            title = envTitle
        } else {
            app = XCUIApplication.withScenario("tables")
            title = "Tables demo"
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(title)")
        row.tap()

        // A CSV file shows as a table: its titles, rows numbered from 1, and its row count.
        open(app, "orders.csv")
        let table = app.collectionViews["file-table"]
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["file-table-status"].label, "3 rows")
        XCTAssertTrue(app.buttons["Units"].exists)
        XCTAssertTrue(table.descendants(matching: .any)["Row 1"].exists)
        XCTAssertTrue(table.descendants(matching: .any)["Notes, Deliver after 4,↵use west door"].exists)
        attach(app, "Table")
        app.navigationBars.buttons.firstMatch.tap()

        // A wide TSV file too, with its first columns in view.
        open(app, "wide.tsv")
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["file-table-status"].label, "300 rows")
        XCTAssertTrue(table.descendants(matching: .any)["Order, B-00001"].exists)
        attach(app, "Wide table")
        app.navigationBars.buttons.firstMatch.tap()

        // A CSV file that won't parse shows its lines under the reason.
        open(app, "broken.csv")
        XCTAssertTrue(app.staticTexts["Can’t preview CSV: unclosed quote at line 3."].waitForExistence(timeout: 10))
        XCTAssertFalse(table.exists)
        attach(app, "Won't parse")
    }

    @MainActor
    private func open(_ app: XCUIApplication, _ name: String) {
        let menu = app.buttons["session-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        menu.tap()
        let open = app.buttons.matching(NSPredicate(format: "label == %@", "Open File…")).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        let field = app.textFields["open-file-search"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(identifier: "open-file-row").firstMatch.waitForExistence(timeout: 10))
        field.typeText(name)
        let result = app.buttons.matching(identifier: "open-file-row").matching(NSPredicate(format: "label == %@", name)).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        result.tap()
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
