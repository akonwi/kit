import Foundation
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
