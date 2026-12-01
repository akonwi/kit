import Foundation
import Sparkle
import Testing
@testable import Kit

struct UpdateFeedPermissionTests {
    private let feed = "https://akonwi.io/kit/appcast.xml"
    private let localFeed = "http://127.0.0.1:8768/appcast.xml"
    private let channelHome = "/Users/someone/.local/state/kit/spike/home"

    @Test func onlyTheReleaseReadsTheRealFeedOverHTTPS() {
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit", feedURL: feed, devHome: nil)?.absoluteString == feed)
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit", feedURL: "http://akonwi.io/kit/appcast.xml",
                                          devHome: nil) == nil)
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit", feedURL: feed, devHome: channelHome) == nil)
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit", feedURL: nil, devHome: nil) == nil)
    }

    @Test func kitDevAndChannelBuildsNeverUpdate() {
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit.dev", feedURL: feed, devHome: nil) == nil)
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit.dev", feedURL: localFeed, devHome: channelHome) == nil)
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit.dev.", feedURL: localFeed, devHome: nil) == nil)
        #expect(UpdateFeedPermission.feed(bundleIdentifier: nil, feedURL: feed, devHome: nil) == nil)
    }

    @Test func aTestBundleReadsOnlyAFeedOnThisMac() {
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit.dev.updtest", feedURL: localFeed,
                                          devHome: channelHome)?.absoluteString == localFeed)
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit.dev.updtest",
                                          feedURL: "http://localhost:8768/appcast.xml", devHome: nil) != nil)
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit.dev.updtest", feedURL: feed, devHome: nil) == nil)
        #expect(UpdateFeedPermission.feed(bundleIdentifier: "com.akonwi.kit.dev.updtest",
                                          feedURL: "http://192.168.1.2:8768/appcast.xml", devHome: nil) == nil)
    }
}

/// Sparkle installs an update whose CFBundleVersion is higher. A release's is
/// its commit count; beta N's is COUNT.N (ADR 0078, package_app.sh).
struct UpdateBuildNumberTests {
    private func newer(_ update: String, than installed: String) -> Bool {
        SUStandardVersionComparator.default.compareVersion(installed, toVersion: update) == .orderedAscending
    }

    @Test func betasAndReleasesFollowTheirCommits() {
        // A later beta of the same commit.
        #expect(newer("3110.2", than: "3110.1"))
        #expect(newer("3110.10", than: "3110.9"))
        // A beta after the release before it.
        #expect(newer("3110.1", than: "3100"))
        // The release, cut from a later commit than its betas.
        #expect(newer("3111", than: "3110.2"))
        // A release from its last beta's commit isn't newer, so make_appcast.sh refuses it.
        #expect(!newer("3110", than: "3110.2"))
        // Today's builds, then the first Sparkle release.
        #expect(newer("3200", than: "3197"))
    }
}
