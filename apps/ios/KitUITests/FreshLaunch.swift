import XCTest

extension XCUIApplication {
    /// The app, set to start without the composer drafts earlier tests left,
    /// since drafts are kept between launches.
    @MainActor static func withoutDrafts() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["KIT_FORGET_DRAFTS"] = "1"
        return app
    }

    /// The app wired to a named in-memory `StubServer` scenario so UI tests
    /// run directly without pairing, Keychain, or a live Kit server.
    @MainActor static func withScenario(_ name: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["KIT_UITEST_SCENARIO"] = name
        return app
    }
}
