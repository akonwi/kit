import AppKit
import Foundation
import Sparkle

/// What finds, downloads and installs app updates for `AppUpdater`.
/// Sparkle, or a stand-in in tests.
@MainActor
protocol AppUpdateEngine: AnyObject {
    /// Gives the engine the updater it reports to.
    func attach(_ updater: AppUpdater)
    /// Starts the scheduled checks.
    func start()
    /// Whether a check from the menu can start now.
    var canCheck: Bool { get }
    /// Checks now for the user, offering what it finds.
    func checkForUpdates()
    /// The channels the updater allows changed.
    func channelsChanged()
}

/// Which builds Sparkle may update, and from which feed. Only Kit for Mac's
/// release reads a feed, over HTTPS. A development bundle with an identity
/// of its own (`com.akonwi.kit.dev.NAME`) reads only a feed on this Mac, for
/// testing an update end to end. Kit Dev, a channel's Kit Dev without its
/// own identity, and a release bound to a channel's home never update.
enum UpdateFeedPermission {
    static let releaseIdentifier = "com.akonwi.kit"
    static let testIdentifierPrefix = "com.akonwi.kit.dev."

    /// The feed a bundle reads, or nil when it never updates itself.
    static func feed(bundleIdentifier: String?, feedURL: String?, devHome: String?) -> URL? {
        guard let bundleIdentifier, let feedURL, let url = URL(string: feedURL),
              let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        if bundleIdentifier == releaseIdentifier {
            return devHome == nil && scheme == "https" ? url : nil
        }
        if bundleIdentifier.hasPrefix(testIdentifierPrefix), bundleIdentifier.count > testIdentifierPrefix.count {
            return ["localhost", "127.0.0.1"].contains(host) && ["http", "https"].contains(scheme) ? url : nil
        }
        return nil
    }

    /// Whether bundle is a test bundle reading a feed on this Mac.
    static func isTest(bundle: Bundle = .main) -> Bool {
        (bundle.bundleIdentifier ?? "").hasPrefix(testIdentifierPrefix) && feed(bundle: bundle) != nil
    }

    static func feed(bundle: Bundle = .main) -> URL? {
        feed(bundleIdentifier: bundle.bundleIdentifier,
             feedURL: bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
             devHome: bundle.object(forInfoDictionaryKey: DevHomeResolver.infoKey) as? String)
    }
}

/// Sparkle, driven by Kit's own update UI (ADR 0078): `KitUserDriver` and
/// the delegate pass what Sparkle reports to `AppUpdater`.
@MainActor
final class SparkleUpdateEngine: AppUpdateEngine {
    private let bundle: Bundle
    private let driver = KitUserDriver()
    private let delegate = SparkleDelegate()
    private var sparkle: SPUUpdater?

    private init(bundle: Bundle) {
        self.bundle = bundle
    }

    /// The engine for bundle, or nil when `UpdateFeedPermission` gives it
    /// no feed.
    static func make(bundle: Bundle = .main) -> SparkleUpdateEngine? {
        UpdateFeedPermission.feed(bundle: bundle) == nil ? nil : SparkleUpdateEngine(bundle: bundle)
    }

    func attach(_ updater: AppUpdater) {
        driver.updater = updater
        delegate.updater = updater
        delegate.bundle = bundle
        delegate.testing = UpdateFeedPermission.isTest(bundle: bundle)
    }

    func start() {
        guard sparkle == nil else { return }
        let sparkle = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: delegate)
        self.sparkle = sparkle
        do {
            try sparkle.start()
        } catch {
            NSLog("Kit update: Sparkle didn't start: %@", String(describing: error))
        }
    }

    var canCheck: Bool { sparkle?.canCheckForUpdates ?? false }

    func checkForUpdates() {
        sparkle?.checkForUpdates()
    }

    func channelsChanged() {
        sparkle?.resetUpdateCycleAfterShortDelay()
    }
}

extension AppUpdater.Found {
    /// The update an appcast item offers, or nil for a version Kit can't
    /// read.
    init?(_ item: SUAppcastItem, stage: Stage = .notDownloaded, userInitiated: Bool = false) {
        guard let version = ReleaseVersion(item.displayVersionString, allowingBeta: true) else { return nil }
        let notes = item.itemDescriptionFormat == "html" ? "" : item.itemDescription ?? ""
        self.init(version: version, notes: notes, stage: stage, userInitiated: userInitiated)
    }
}

extension AppUpdateFailure {
    init(_ error: any Error, installed: URL = Bundle.main.bundleURL) {
        let error = error as NSError
        self.init(domain: error.domain, code: error.code, description: error.localizedDescription,
                  folder: installed.deletingLastPathComponent().path)
    }
}

/// Sparkle's user driver: what Sparkle would show, passed to `AppUpdater`,
/// which shows it in the update chip and sheet. Sparkle calls it on the main
/// thread.
private final class KitUserDriver: NSObject, SPUUserDriver {
    nonisolated(unsafe) weak var updater: AppUpdater?

    private func on(_ body: @MainActor (AppUpdater) -> Void) {
        MainActor.assumeIsolated {
            if let updater { body(updater) }
        }
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        // Kit always checks (ADR 0048); Info.plist says so, so this isn't asked.
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let stage: AppUpdater.Found.Stage = switch state.stage {
        case .downloaded: .downloaded
        case .installing: .installing
        default: .notDownloaded
        }
        guard let found = AppUpdater.Found(appcastItem, stage: stage, userInitiated: state.userInitiated) else {
            reply(.dismiss)
            return
        }
        let answer = UncheckedReply(reply)
        on { $0.found(found) { answer.send($0 == .install ? .install : .dismiss) } }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        on { $0.notFound() }
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let failure = AppUpdateFailure(error)
        on { $0.failed(failure) }
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        on { $0.downloadStarted() }
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        on { $0.downloadExpects(expectedContentLength) }
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        on { $0.downloadReceived(length) }
    }

    func showDownloadDidStartExtractingUpdate() {
        on { $0.unpacking() }
    }

    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let answer = UncheckedReply(reply)
        on { $0.readyToRelaunch { answer.send($0 == .install ? .install : .dismiss) } }
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        let retry = UncheckedAction(retryTerminatingApplication)
        on { $0.installing(quit: applicationTerminated) { retry.run() } }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() {
        on { $0.showOffer() }
    }

    func dismissUpdateInstallation() {
        on { $0.sessionEnded() }
    }
}

/// Sparkle's delegate: the feed `UpdateFeedPermission` allows, the
/// channels Kit takes, and updates readied in the background. A test bundle
/// logs what Sparkle did, for `sparkle_update_test.sh`, and with
/// `KIT_SPARKLE_TEST_RELAUNCH=1` relaunches as soon as an update is ready,
/// as Relaunch to update does.
private final class SparkleDelegate: NSObject, SPUUpdaterDelegate {
    nonisolated(unsafe) weak var updater: AppUpdater?
    nonisolated(unsafe) var bundle: Bundle = .main
    nonisolated(unsafe) var testing = false

    private func log(_ message: String) {
        if testing { NSLog("Kit update: %@", message) }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        log("found \(item.displayVersionString) (\(item.versionString))")
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        log("cycle finished: " + (error.map { String(describing: $0) } ?? "no error"))
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        UpdateFeedPermission.feed(bundle: bundle)?.absoluteString
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard UpdateFeedPermission.feed(bundle: bundle) != nil else {
            throw NSError(domain: AppUpdateFailure.sparkleDomain, code: 5, userInfo: [
                NSLocalizedDescriptionKey: "This build doesn’t update itself.",
            ])
        }
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        MainActor.assumeIsolated { self.updater?.channels ?? [] }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        guard let found = AppUpdater.Found(item, stage: .installing) else { return false }
        let relaunch = UncheckedAction(immediateInstallHandler)
        log("\(item.versionString) installs on quit")
        MainActor.assumeIsolated { self.updater?.readyOnQuit(found) { relaunch.run() } }
        if testing, ProcessInfo.processInfo.environment["KIT_SPARKLE_TEST_RELAUNCH"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                MainActor.assumeIsolated { self?.updater?.relaunch() }
            }
        }
        // Kit keeps the block for Relaunch to update; Sparkle still installs
        // the update when Kit quits.
        return self.updater != nil
    }
}

/// A Sparkle reply block, which Sparkle calls on the main thread.
private struct UncheckedReply: @unchecked Sendable {
    let reply: (SPUUserUpdateChoice) -> Void
    init(_ reply: @escaping (SPUUserUpdateChoice) -> Void) { self.reply = reply }
    func send(_ choice: SPUUserUpdateChoice) { reply(choice) }
}

/// A Sparkle block, which Sparkle calls on the main thread.
private struct UncheckedAction: @unchecked Sendable {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    func run() { action() }
}
