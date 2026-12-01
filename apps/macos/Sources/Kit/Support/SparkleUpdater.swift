import AppKit
import Foundation
import Sparkle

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

    static func feed(bundle: Bundle = .main) -> URL? {
        feed(bundleIdentifier: bundle.bundleIdentifier,
             feedURL: bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
             devHome: bundle.object(forInfoDictionaryKey: DevHomeResolver.infoKey) as? String)
    }
}

/// Spike: Sparkle with its standard driver, started only for a bundle that
/// `UpdateFeedPermission` allows. No release bundle carries a feed yet, so
/// releases keep `AppUpdater`.
@MainActor
final class SparkleUpdater: NSObject, SPUUpdaterDelegate {
    static let shared = SparkleUpdater()

    private var controller: SPUStandardUpdaterController?

    func start() {
        guard controller == nil, let feed = UpdateFeedPermission.feed() else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        do {
            try controller.updater.start()
        } catch {
            NSLog("Kit update: Sparkle didn't start: %@", String(describing: error))
            return
        }
        NSLog("Kit update: reading %@", feed.absoluteString)
        controller.updater.checkForUpdatesInBackground()
    }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        MainActor.assumeIsolated { UpdateFeedPermission.feed()?.absoluteString }
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        NSLog("Kit update: found %@ (%@)", item.displayVersionString, item.versionString)
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock: @escaping () -> Void) -> Bool {
        NSLog("Kit update: %@ installs on quit", item.versionString)
        return false
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        NSLog("Kit update: cycle finished: %@", error.map { String(describing: $0) } ?? "no error")
    }
}
