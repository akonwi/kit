import XCTest

/// Deletes an open session from another client, on the paired server of an
/// isolated Kit home, and checks that the app closes it (ADR 0089). Run by
/// script/test_session_deleted.sh, which names a session it can delete.
final class SessionDeletedUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The server's notice closes the session's screen and takes its row
    /// from the list, sooner than the list's next refresh, which would only
    /// hide the row and never closes a screen.
    @MainActor
    func testAnOpenSessionClosesWhenDeletedElsewhere() throws {
        let environment = ProcessInfo.processInfo.environment
        let app: XCUIApplication
        let title: String
        let deleteRemotely: (() throws -> Void)?
        if let envTitle = environment["KIT_DELETED_SESSION"], !envTitle.isEmpty,
           let session = environment["KIT_DELETED_SESSION_ID"], !session.isEmpty,
           let home = environment["KIT_DELETED_SESSION_HOME"], !home.isEmpty {
            let server = try OtherClient(home: home)
            app = XCUIApplication.withoutDrafts()
            title = envTitle
            deleteRemotely = { XCTAssertEqual(try server.delete(session), 204) }
        } else {
            app = XCUIApplication.withScenario("session-deleted")
            title = "Deleted elsewhere"
            deleteRemotely = nil
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "\(title) is listed")
        row.tap()
        let menu = app.buttons["session-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15), "\(title) opens")
        attach(app, "Open")

        try deleteRemotely?()
        XCTAssertTrue(waitForAbsence(menu, timeout: 10), "The deleted session's screen closes")
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 2), "The list shows again")
        XCTAssertTrue(waitForAbsence(row, timeout: 2), "Its row is gone")
        attach(app, "Closed after deletion elsewhere")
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

/// The other client: deletes through the server's API with the isolated
/// home's credentials, read from its run/server.json and server.token.
private struct OtherClient {
    let base: String
    let headers: [String: String]

    init(home: String) throws {
        let run = URL(fileURLWithPath: home).appendingPathComponent("run")
        let info = try JSONSerialization.jsonObject(with: Data(contentsOf: run.appendingPathComponent("server.json")))
            as? [String: Any] ?? [:]
        let token = try String(contentsOf: run.appendingPathComponent("server.token"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let base = info["url"] as? String, let instance = info["instanceId"] as? String,
              let version = info["protocolVersion"] else { throw XCTSkip("The home's server.json is incomplete.") }
        self.base = base
        headers = ["Authorization": "Bearer \(token)", "X-Kit-Instance-ID": instance,
                   "X-Kit-Protocol-Version": "\(version)"]
    }

    /// Deletes the session and answers the response's status.
    func delete(_ session: String) throws -> Int {
        var request = URLRequest(url: URL(string: base + "/v1/sessions/\(session)")!)
        request.httpMethod = "DELETE"
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        final class Box: @unchecked Sendable { var result: Result<Int, Error> = .failure(URLError(.timedOut)) }
        let box = Box(), done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { _, response, error in
            defer { done.signal() }
            if let error { box.result = .failure(error); return }
            box.result = .success((response as? HTTPURLResponse)?.statusCode ?? 0)
        }.resume()
        _ = done.wait(timeout: .now() + 10)
        return try box.result.get()
    }
}
