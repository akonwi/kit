import Foundation
import Testing
@testable import Kit

/// The isolated home is a static computed property reading process state, so
/// these tests exercise the resolver through injectable inputs rather than
/// this process's own environment and bundle.
struct DevHomeResolutionTests {
    @Test func bundledDevelopmentHomeIgnoresKitHome() throws {
        // Every agent shell under a server inherits its KIT_HOME, and `open`
        // passes it to the app.
        let home = try DevHomeResolver.resolve(
            environment: ["KIT_HOME": "/Users/me/.kit"],
            bundledHome: "/tmp/bundled-home"
        )
        #expect(home == URL(fileURLWithPath: "/tmp/bundled-home", isDirectory: true).standardizedFileURL)
    }

    @Test func devHomeOverridesBundledDevelopmentHome() throws {
        let home = try DevHomeResolver.resolve(
            environment: ["KIT_HOME": "/Users/me/.kit", "KIT_DEV_HOME": "/tmp/dev-home"],
            bundledHome: "/tmp/bundled-home"
        )
        #expect(home == URL(fileURLWithPath: "/tmp/dev-home", isDirectory: true).standardizedFileURL)
    }

    @Test func kitHomeOverridesSharedDefaultWithoutBundledHome() throws {
        // A release bundle carries no home, so it reads KIT_HOME as before,
        // and never KIT_DEV_HOME.
        let home = try DevHomeResolver.resolve(
            environment: ["KIT_HOME": "/tmp/env-home", "KIT_DEV_HOME": "/tmp/dev-home"],
            bundledHome: nil
        )
        #expect(home == URL(fileURLWithPath: "/tmp/env-home", isDirectory: true).standardizedFileURL)
    }

    @Test func bundledDevelopmentHomeBeatsSharedDefault() throws {
        let home = try DevHomeResolver.resolve(
            environment: [:],
            bundledHome: "/tmp/bundled-home"
        )
        #expect(home == URL(fileURLWithPath: "/tmp/bundled-home", isDirectory: true).standardizedFileURL)
    }

    @Test func noHomeFallsBackToSharedDefault() throws {
        let home = try DevHomeResolver.resolve(environment: ["KIT_DEV_HOME": "/tmp/dev-home"], bundledHome: nil)
        #expect(home.path.hasSuffix("/.kit"))
    }

    @Test func emptyValuesAreIgnored() throws {
        let home = try DevHomeResolver.resolve(
            environment: ["KIT_HOME": "", "KIT_DEV_HOME": ""],
            bundledHome: ""
        )
        #expect(home.path.hasSuffix("/.kit"))
    }
}
