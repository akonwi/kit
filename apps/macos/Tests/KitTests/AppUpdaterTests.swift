import AppKit
import Foundation
import Testing
@testable import Kit

struct ReleaseVersionTests {
    @Test func parsesReleaseVersionsAndComparesThemNumerically() throws {
        let version = try #require(ReleaseVersion("v0.10.2"))
        #expect(version.description == "0.10.2")
        #expect(try #require(ReleaseVersion("0.9.9")) < version)
        #expect(try #require(ReleaseVersion("1.0.0")) > version)
        #expect(ReleaseVersion("0.10.2") == version)
    }

    @Test(arguments: ["", "dev", "1.2", "1.2.3.4", "1.2.3-rc.1", "01.2.3", "1..3", "vv1.2.3"])
    func rejectsAnythingButAReleaseVersion(text: String) {
        #expect(ReleaseVersion(text) == nil)
    }

    @Test func appBetasComeBeforeTheirReleaseAndAfterTheOneBefore() throws {
        let beta = try #require(ReleaseVersion("0.25.0-beta.2", allowingBeta: true))
        #expect(beta.description == "0.25.0-beta.2")
        #expect(beta.beta == 2)
        #expect(try #require(ReleaseVersion("0.25.0-beta.1", allowingBeta: true)) < beta)
        #expect(try #require(ReleaseVersion("0.25.0-beta.10", allowingBeta: true)) > beta)
        #expect(try #require(ReleaseVersion("0.25.0")) > beta)
        #expect(try #require(ReleaseVersion("0.24.9")) < beta)
    }

    @Test(arguments: ["0.25.0-beta.0", "0.25.0-beta.01", "0.25.0-beta", "0.25.0-beta.", "0.25.0-rc.1", "0.25.0-beta.1.2"])
    func rejectsAnythingButABeta(text: String) {
        #expect(ReleaseVersion(text, allowingBeta: true) == nil)
    }

    @Test func onlyAppTagsNameBetas() {
        #expect(ReleaseVersion("0.25.0-beta.1") == nil)
        #expect(ReleaseArtifact.app.version(of: "macos-v0.25.0-beta.1")?.description == "0.25.0-beta.1")
        #expect(ReleaseArtifact.cli.version(of: "v0.69.0-beta.1") == nil)
    }

    @Test func eachArtifactReadsOnlyItsOwnTags() {
        #expect(ReleaseArtifact.app.version(of: "macos-v0.5.0")?.description == "0.5.0")
        #expect(ReleaseArtifact.app.version(of: "v0.48.0") == nil)
        #expect(ReleaseArtifact.cli.version(of: "v0.48.0")?.description == "0.48.0")
        #expect(ReleaseArtifact.cli.version(of: "macos-v0.5.0") == nil)
    }
}

struct KitReleasesTests {
    @Test func newestSkipsDraftsPrereleasesAndOtherArtifacts() throws {
        let data = AppUpdateFixture.list([
            .init(tag: "macos-v0.7.0", draft: true),
            .init(tag: "macos-v0.6.0", prerelease: true),
            .init(tag: "v0.49.0"),
            .init(tag: "macos-v0.5.1", digest: "sha256:ABCDEF"),
            .init(tag: "macos-v0.5.0"),
        ])

        let app = try #require(try KitReleases.newest(.app, in: data))
        #expect(app.tag == "macos-v0.5.1")
        #expect(app.notes == "## Fixed\n- macos-v0.5.1")
        #expect(app.url == URL(string: "https://github.com/akonwi/kit/releases/tag/macos-v0.5.1"))
        #expect(app.appArchive == KitRelease.Asset(
            name: "kit_macos-v0.5.1_darwin_arm64.zip",
            url: URL(string: "https://example.invalid/kit_macos-v0.5.1_darwin_arm64.zip")!,
            size: 1024, sha256: "abcdef"))
        #expect(try KitReleases.newest(.cli, in: data)?.tag == "v0.49.0")
    }

    /// A beta is a prerelease tagged macos-vX.Y.Z-beta.N, listed only when
    /// betas are asked for.
    @Test func betasAreListedOnlyWhenAskedFor() throws {
        let page = try KitReleasePage(AppUpdateFixture.list([
            .init(tag: "macos-v0.26.0-beta.1", prerelease: true),
            .init(tag: "macos-v0.25.0-beta.3"),
            .init(tag: "macos-v0.25.0-rc.1", prerelease: true),
            .init(tag: "macos-v0.24.0"),
        ]))

        #expect(page.releases(.app).map(\.tag) == ["macos-v0.24.0"])
        #expect(page.releases(.app, betas: true).map(\.tag) == ["macos-v0.26.0-beta.1", "macos-v0.24.0"])
    }
}

/// Sparkle, as `AppUpdater` sees it.
@MainActor final class FakeUpdateEngine: AppUpdateEngine {
    private(set) var started = 0
    private(set) var checks = 0
    private(set) var channelChanges = 0
    var canCheck = true

    func attach(_ updater: AppUpdater) {}
    func start() { started += 1 }
    func checkForUpdates() { checks += 1 }
    func channelsChanged() { channelChanges += 1 }
}

/// The alerts an updater showed.
@MainActor final class ShownAlerts {
    private(set) var shown: [String] = []
    func show(_ title: String, _ message: String) { shown.append("\(title) \(message)") }
}

/// Sparkle's answers to one question.
@MainActor final class Replies {
    private(set) var choices: [AppUpdater.Choice] = []
    var reply: (AppUpdater.Choice) -> Void { { self.choices.append($0) } }
}

extension AppUpdater {
    /// An updater for Kit for Mac at current, which reads list from GitHub.
    static func testing(_ current: String?, list: Data = Data(), engine: FakeUpdateEngine? = FakeUpdateEngine(),
                        alerts: ShownAlerts = ShownAlerts(), readsReleases: Bool = true,
                        defaults: UserDefaults = TestDefaults.make()) -> AppUpdater {
        var effects = Effects.fixture(list: list)
        effects.alert = { alerts.show($0, $1) }
        return AppUpdater(current: current.flatMap { ReleaseVersion($0, allowingBeta: true) }, readsReleases: readsReleases,
                          engine: engine, effects: effects, defaults: defaults)
    }
}

@MainActor struct AppUpdaterTests {
    private func found(_ version: String, notes: String = "", stage: AppUpdater.Found.Stage = .notDownloaded,
                       menu: Bool = false) -> AppUpdater.Found {
        .init(version: ReleaseVersion(version, allowingBeta: true)!, notes: notes, stage: stage, userInitiated: menu)
    }

    @Test func developmentBuildsHaveNoUpdaterAndNeverCheck() {
        let engine = FakeUpdateEngine()
        let alerts = ShownAlerts()
        let updater = AppUpdater.testing(nil, engine: engine, alerts: alerts, readsReleases: false)

        updater.start()
        updater.checkFromMenu()

        #expect(!updater.updates)
        #expect(engine.started == 0)
        #expect(engine.checks == 0)
        #expect(alerts.shown == ["Updates are off for this build Development builds don’t check for updates."])
        #expect(updater.releaseNotesURL == URL(string: "https://github.com/akonwi/kit/releases"))
    }

    @Test func releaseNotesOpenTheRunningAppsRelease() {
        #expect(AppUpdater.testing("0.5.0").releaseNotesURL == URL(string: "https://github.com/akonwi/kit/releases/tag/macos-v0.5.0"))
        #expect(AppUpdater.testing("0.5.0-beta.1").releaseNotesURL
                == URL(string: "https://github.com/akonwi/kit/releases/tag/macos-v0.5.0-beta.1"))
    }

    /// Sparkle downloads in the background without a word; the chip appears
    /// once the update is ready, and Relaunch to update installs it. A quit
    /// that was cancelled leaves Relaunch to update working.
    @Test func aBackgroundUpdateShowsOnlyOnceReady() {
        let updater = AppUpdater.testing("0.5.0", readsReleases: false)
        var relaunches = 0

        updater.readyOnQuit(found("0.5.1", notes: "- Faster tabs", stage: .installing)) { relaunches += 1 }

        #expect(updater.state == .ready(KitRelease(tag: "macos-v0.5.1", version: ReleaseVersion("0.5.1")!, notes: "- Faster tabs",
                                                   url: URL(string: "https://github.com/akonwi/kit/releases/tag/macos-v0.5.1")!,
                                                   publishedAt: nil, assets: [])))
        updater.relaunch()
        updater.relaunch()
        #expect(relaunches == 2)
    }

    /// Check for Updates… asks Sparkle, shows the sheet for what it finds,
    /// and Update downloads with progress until Relaunch to update.
    @Test func theMenuOffersAnUpdateThatDownloadsUntilRelaunch() throws {
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 400, height: 300))
        defer { window.close() }
        let engine = FakeUpdateEngine()
        let updater = AppUpdater.testing("0.5.0", engine: engine, readsReleases: false)
        updater.frontWindow = { [window] in window }
        let offer = Replies()
        let ready = Replies()

        updater.checkFromMenu()
        #expect(engine.checks == 1)
        updater.found(found("0.5.1", menu: true), reply: offer.reply)
        let release = try #require(updater.state.release)
        #expect(updater.state == .available(release))
        #expect(updater.sheetPending)

        updater.update()
        #expect(offer.choices == [.install])
        #expect(updater.state == .updating(release, progress: nil))
        updater.downloadStarted()
        updater.downloadExpects(200)
        updater.downloadReceived(51)
        #expect(updater.state == .updating(release, progress: 0.25))
        updater.downloadReceived(149)
        #expect(updater.state == .updating(release, progress: 1))
        updater.unpacking()
        #expect(updater.state == .updating(release, progress: nil))
        updater.readyToRelaunch(reply: ready.reply)
        #expect(updater.state == .ready(release))

        updater.relaunch()
        #expect(ready.choices == [.install])
    }

    /// Later answers Sparkle and keeps the offer. Update then asks Sparkle
    /// again and installs what it offers.
    @Test func updateAfterLaterAsksSparkleAgain() throws {
        let engine = FakeUpdateEngine()
        let updater = AppUpdater.testing("0.5.0", engine: engine, readsReleases: false)
        let first = Replies()
        let second = Replies()
        updater.found(found("0.5.1"), reply: first.reply)
        let release = try #require(updater.state.release)

        updater.later()
        updater.sessionEnded()
        #expect(first.choices == [.later])
        #expect(updater.state == .available(release))

        updater.update()
        #expect(engine.checks == 1)
        #expect(updater.state == .updating(release, progress: nil))
        updater.found(found("0.5.1"), reply: second.reply)
        #expect(second.choices == [.install])
        #expect(updater.state == .updating(release, progress: nil))
    }

    /// Relaunch to update after quitting was cancelled asks Kit to quit again.
    @Test func aCancelledQuitCanBeRetried() {
        let updater = AppUpdater.testing("0.5.0", readsReleases: false)
        let offer = Replies()
        let ready = Replies()
        var retries = 0
        updater.found(found("0.5.1"), reply: offer.reply)
        updater.update()
        updater.readyToRelaunch(reply: ready.reply)

        updater.relaunch()
        updater.installing(quit: false) { retries += 1 }
        updater.relaunch()

        #expect(ready.choices == [.install])
        #expect(retries == 1)
    }

    @Test func theMenuSaysWhenKitIsUpToDate() {
        let alerts = ShownAlerts()
        let updater = AppUpdater.testing("0.5.1", alerts: alerts, readsReleases: false)

        updater.checkFromMenu()
        updater.notFound()

        #expect(updater.state == .idle)
        #expect(alerts.shown == ["Kit is up to date Kit 0.5.1 is the newest version."])
    }

    @Test func theMenuSaysWhenSparkleCouldntCheck() {
        let alerts = ShownAlerts()
        let updater = AppUpdater.testing("0.5.0", alerts: alerts, readsReleases: false)

        updater.checkFromMenu()
        updater.failed(AppUpdateFailure(domain: AppUpdateFailure.sparkleDomain, code: 1002, description: "", folder: "/Applications"))

        #expect(updater.state == .idle)
        #expect(alerts.shown == ["Kit couldn’t check for updates Try again later, or download the release yourself."])
    }

    /// While Sparkle works in the background, the menu says so instead of
    /// asking it to check again.
    @Test func theMenuWaitsForABackgroundCheck() {
        let engine = FakeUpdateEngine()
        engine.canCheck = false
        let alerts = ShownAlerts()
        let updater = AppUpdater.testing("0.5.0", engine: engine, alerts: alerts, readsReleases: false)

        updater.checkFromMenu()

        #expect(engine.checks == 0)
        #expect(alerts.shown == ["Kit is checking for updates Kit 0.5.0 shows what it finds when it’s done."])
    }

    /// Sparkle takes a second check while the first shows nothing yet and
    /// drops it, so Kit doesn't ask; while an update downloads, the menu
    /// says so instead of showing the sheet.
    @Test func theMenuDoesntCheckTwice() throws {
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 400, height: 300))
        defer { window.close() }
        let engine = FakeUpdateEngine()
        let alerts = ShownAlerts()
        let updater = AppUpdater.testing("0.5.0", engine: engine, alerts: alerts, readsReleases: false)
        updater.frontWindow = { [window] in window }

        updater.checkFromMenu()
        updater.checkFromMenu()
        #expect(engine.checks == 1)
        updater.found(found("0.5.1", menu: true), reply: Replies().reply)
        updater.sheetShown()
        updater.update()
        updater.checkFromMenu()
        updater.showOffer()

        #expect(engine.checks == 1)
        #expect(!updater.sheetPending)
        #expect(alerts.shown == ["Kit is checking for updates Kit 0.5.0 shows what it finds when it’s done.",
                                 "Kit is downloading 0.5.1 Kit asks to relaunch when it’s ready to install.",
                                 "Kit is downloading 0.5.1 Kit asks to relaunch when it’s ready to install."])
    }

    /// An update that fails as it installs shows the failure, and Relaunch
    /// to update no longer answers Sparkle.
    @Test func aFailedInstallReplacesRelaunch() throws {
        let engine = FakeUpdateEngine()
        let updater = AppUpdater.testing("0.5.0", engine: engine, readsReleases: false)
        let ready = Replies()
        updater.found(found("0.5.1"), reply: Replies().reply)
        let release = try #require(updater.state.release)
        updater.update()
        updater.readyToRelaunch(reply: ready.reply)
        updater.relaunch()
        let failure = AppUpdateFailure(title: "Kit couldn’t install the update.", detail: "")

        updater.failed(failure)
        updater.sessionEnded()
        updater.relaunch()

        #expect(updater.state == .failed(release, failure))
        #expect(ready.choices == [.install])
        #expect(engine.checks == 0)
    }

    /// With an update ready, the menu shows its sheet without checking.
    @Test func theMenuShowsAReadyUpdate() {
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 400, height: 300))
        defer { window.close() }
        let engine = FakeUpdateEngine()
        let updater = AppUpdater.testing("0.5.0", engine: engine, readsReleases: false)
        updater.frontWindow = { [window] in window }
        updater.readyOnQuit(found("0.5.1", stage: .installing)) {}

        updater.checkFromMenu()

        #expect(engine.checks == 0)
        #expect(updater.sheetPending)
    }

    @Test func aFailedUpdateOffersTryAgain() throws {
        let engine = FakeUpdateEngine()
        let updater = AppUpdater.testing("0.5.0", engine: engine, readsReleases: false)
        let offer = Replies()
        updater.found(found("0.5.1"), reply: offer.reply)
        let release = try #require(updater.state.release)
        updater.update()
        let failure = AppUpdateFailure(domain: AppUpdateFailure.sparkleDomain, code: 3001, description: "", folder: "/Applications")

        updater.failed(failure)
        updater.sessionEnded()
        #expect(updater.state == .failed(release, failure))

        updater.update()
        #expect(engine.checks == 1)
        #expect(updater.state == .updating(release, progress: nil))
    }

    /// A release Sparkle offers takes GitHub's notes once the list is read.
    @Test func anOfferTakesGitHubsNotes() async throws {
        let updater = AppUpdater.testing("0.5.0", list: AppUpdateFixture.list([
            .init(tag: "macos-v0.5.1", body: "## What's changed\n- Faster tabs"), .init(tag: "v0.49.0"), .init(tag: "macos-v0.5.0"),
        ]))
        updater.found(found("0.5.1", notes: "From the feed"), reply: Replies().reply)
        #expect(updater.state.release?.notes == "From the feed")

        #expect(await updater.check() == true)

        #expect(updater.state.release?.notes == "## What's changed\n- Faster tabs")
        #expect(updater.newestCLI?.tag == "v0.49.0")
    }

    /// Get beta updates lets Sparkle offer betas, lists them, and is kept.
    @Test func betasAreAChannelAndAreListed() async {
        let engine = FakeUpdateEngine()
        let defaults = TestDefaults.make()
        let list = AppUpdateFixture.list([.init(tag: "macos-v0.6.0-beta.1", prerelease: true), .init(tag: "macos-v0.5.1"),
                                          .init(tag: "macos-v0.5.0")])
        let updater = AppUpdater.testing("0.5.0", list: list, engine: engine, defaults: defaults)
        await updater.check()
        #expect(updater.channels.isEmpty)
        #expect(updater.releasesSince.map(\.tag) == ["macos-v0.5.1"])

        updater.setBetas(true)
        await updater.check()

        #expect(updater.channels == ["beta"])
        #expect(engine.channelChanges == 1)
        #expect(updater.releasesSince.map(\.tag) == ["macos-v0.6.0-beta.1", "macos-v0.5.1"])
        #expect(AppUpdater.testing("0.5.0", defaults: defaults).betas)
    }
}

struct AppUpdateFailureTests {
    @Test func sparklesErrorsSayWhatToDo() {
        func failure(_ code: Int) -> AppUpdateFailure {
            AppUpdateFailure(domain: AppUpdateFailure.sparkleDomain, code: code, description: "It broke.", folder: "/Applications")
        }
        #expect(failure(1005) == AppUpdateFailure(title: "Kit is running from a temporary location.",
                                                  detail: "Move Kit to Applications, open it from there, and try again."))
        #expect(failure(3002) == AppUpdateFailure(title: "The download isn’t signed by Kit.",
                                                  detail: "Kit only installs updates signed with its key. Try again, or download the release yourself."))
        #expect(failure(4007) == AppUpdateFailure(
            title: "Kit wasn’t allowed to replace the installed app.",
            detail: "Replacing it in /Applications needs an administrator’s permission. Try again and allow it, or download the release yourself."))
        #expect(failure(4012) == AppUpdateFailure(
            title: "Kit can’t change /Applications.",
            detail: "Move Kit to a folder you can change, such as Applications, or download the release yourself."))
        #expect(failure(4005) == AppUpdateFailure(title: "Kit couldn’t install the update.",
                                                  detail: "It broke. Try again, or download the release yourself."))
        #expect(AppUpdateFailure(domain: NSURLErrorDomain, code: -1009, description: "You’re offline.", folder: "/Applications")
                == AppUpdateFailure(title: "The download didn’t finish.", detail: "You’re offline. Try again, or download the release yourself."))
    }
}

/// Settings › Updates: Kit's version, its update's state, and one action.
@MainActor struct UpdatesStatusTests {
    @Test func eachStateSaysWhereTheUpdateStandsWithItsAction() {
        let updater = AppUpdater.testing("0.5.0", readsReleases: false)
        #expect(UpdatesStatus(updater) == UpdatesStatus(title: "Kit 0.5.0", detail: "Kit checks for updates every two hours.", action: .check))

        updater.found(.init(version: ReleaseVersion("0.5.1")!), reply: { _ in })
        #expect(UpdatesStatus(updater) == UpdatesStatus(title: "Kit 0.5.0", detail: "Kit 0.5.1 is available.", action: .show))

        updater.update()
        updater.downloadExpects(100)
        updater.downloadReceived(42)
        #expect(UpdatesStatus(updater) == UpdatesStatus(title: "Kit 0.5.0", detail: "Downloading Kit 0.5.1… 42%", action: nil))

        updater.readyToRelaunch(reply: { _ in })
        #expect(UpdatesStatus(updater) == UpdatesStatus(
            title: "Kit 0.5.0", detail: "Kit 0.5.1 is ready. It installs when you relaunch or quit.", action: .relaunch))

        let failing = AppUpdater.testing("0.5.0", readsReleases: false)
        failing.found(.init(version: ReleaseVersion("0.5.1")!), reply: { _ in })
        failing.update()
        failing.failed(AppUpdateFailure(title: "The download didn’t finish.", detail: ""))
        #expect(UpdatesStatus(failing) == UpdatesStatus(title: "Kit 0.5.0", detail: "The download didn’t finish.", action: .retry))

        #expect(UpdatesStatus(AppUpdater.testing(nil, readsReleases: false))
                == UpdatesStatus(title: "Kit for Mac", detail: "Development builds don’t check for updates.", action: nil))
    }
}

struct ServersSettingsTests {
    @Test func updateCommandNamesTheAppsHome() {
        #expect(KitUpdateTerminal.command(home: URL(fileURLWithPath: "/Users/me/.kit")) == "KIT_HOME='/Users/me/.kit' kit update\n")
        #expect(KitUpdateTerminal.command(home: URL(fileURLWithPath: "/tmp/it's")) == "KIT_HOME='/tmp/it'\\''s' kit update\n")
        #expect(KitUpdateTerminal.command(home: URL(fileURLWithPath: "/tmp/line\nbreak")) == nil)
    }
}

enum AppUpdateFixture {
    struct Listed {
        var tag: String
        var draft = false
        var prerelease = false
        var digest: String? = nil
        var body: String? = nil
        var published = "2025-05-01T12:00:00Z"
    }

    static func list(_ releases: [Listed]) -> Data {
        let objects: [[String: Any]] = releases.map { release in
            var asset: [String: Any] = [
                "name": "kit_\(release.tag)_darwin_arm64.zip",
                "browser_download_url": "https://example.invalid/kit_\(release.tag)_darwin_arm64.zip",
                "size": 1024,
            ]
            if let digest = release.digest { asset["digest"] = digest }
            return [
                "tag_name": release.tag, "body": release.body ?? "## Fixed\n- \(release.tag)", "draft": release.draft,
                "prerelease": release.prerelease, "published_at": release.published, "assets": [asset],
            ]
        }
        return try! JSONSerialization.data(withJSONObject: objects)
    }
}

extension AppUpdater.Effects {
    static func fixture(list: Data) -> Self {
        Self(fetchList: { _ in list }, alert: { _, _ in })
    }
}
