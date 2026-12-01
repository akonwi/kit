import AppKit
import Foundation
import Observation

/// Kit for Mac's updates (ADR 0048, ADR 0078). Sparkle finds, downloads,
/// verifies and installs them, and this model turns what it reports into the
/// update chip and sheet. GitHub's release list gives the notes of every
/// release since this one and the newest `kit`. A build that doesn't update
/// itself has no engine and never checks.
@MainActor @Observable
final class AppUpdater {
    enum State: Equatable {
        case idle
        case available(KitRelease)
        /// Downloading and verifying, with the download's fraction once known.
        case updating(KitRelease, progress: Double?)
        /// Verified and waiting for a relaunch or quit to install.
        case ready(KitRelease)
        case failed(KitRelease, AppUpdateFailure)

        var release: KitRelease? {
            switch self {
            case .idle: nil
            case .available(let release), .updating(let release, _), .ready(let release), .failed(let release, _): release
            }
        }

        /// The same state about release.
        func with(_ release: KitRelease) -> State {
            switch self {
            case .idle: .idle
            case .available: .available(release)
            case .updating(_, let progress): .updating(release, progress: progress)
            case .ready: .ready(release)
            case .failed(_, let failure): .failed(release, failure)
            }
        }
    }

    /// An answer to the update Sparkle offers.
    enum Choice: Equatable {
        case install
        /// Not now: Sparkle offers it again later, and a downloaded update
        /// still installs when Kit quits.
        case later
    }

    /// An update Sparkle found.
    struct Found: Equatable {
        enum Stage: Equatable {
            case notDownloaded
            /// Downloaded in the background, not yet unpacked.
            case downloaded
            /// Unpacked and waiting for Kit to quit.
            case installing
        }

        let version: ReleaseVersion
        /// The feed's notes, in Markdown, for a release GitHub doesn't list.
        var notes = ""
        var stage = Stage.notDownloaded
        /// Whether Kit › Check for Updates… found it.
        var userInitiated = false
    }

    /// The updater's work outside Sparkle, replaced in tests.
    struct Effects {
        /// Fetches a page of GitHub's release list, counting from 1.
        var fetchList: (Int) async throws -> Data
        /// Shows an alert with a title and a message.
        var alert: @MainActor (String, String) -> Void
    }

    static let shared = AppUpdater()
    static let betasKey = "AppUpdateBetas"

    private(set) var state: State = .idle
    /// The newest `kit` release, for Settings › Servers.
    private(set) var newestCLI: KitRelease?
    /// Every release newer than this app, newest first, for the update
    /// sheet. Releases on pages that didn't load are missing.
    private(set) var releasesSince: [KitRelease] = []
    /// The menu found an update for a session window's chip to show.
    private(set) var sheetPending = false
    /// Kit › Release Notes found this app's release for the key session
    /// window to show.
    private(set) var releaseNotesPending: KitRelease?
    /// Settings › Updates › Get beta updates.
    private(set) var betas: Bool
    /// The frontmost session window, which shows the menu's update sheet.
    @ObservationIgnored var frontWindow: (() -> NSWindow?)?
    /// This app's version, or nil for a build that doesn't update itself.
    let current: ReleaseVersion?
    /// Whether this build reads GitHub's release list: Kit for Mac's release.
    let readsReleases: Bool
    @ObservationIgnored private let engine: (any AppUpdateEngine)?
    @ObservationIgnored private let effects: Effects
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var schedule: Task<Void, Never>?
    /// This app's release, once a check has listed it.
    @ObservationIgnored private var installedRelease: KitRelease?
    /// The releases since this app that a check read every page it needed
    /// for, kept until a newer release is out, so later checks make one
    /// request.
    @ObservationIgnored private var completeSince: [KitRelease]?
    /// The check under way, which a check asked for meanwhile waits on, so
    /// an older answer never replaces a newer one.
    @ObservationIgnored private var checking: Task<Bool?, Never>?
    /// Sparkle's question about the update it offers, answered once.
    @ObservationIgnored private var reply: ((Choice) -> Void)?
    /// Installs the update Sparkle readied in the background and relaunches
    /// Kit. It can be used again, as after a quit that was cancelled.
    @ObservationIgnored private var relaunchNow: (() -> Void)?
    /// Asks Kit to quit again to install, after a quit Sparkle asked for
    /// was cancelled.
    @ObservationIgnored private var retryQuit: (() -> Void)?
    /// Update or Relaunch was asked for while Sparkle had no question
    /// open, so the update it offers next is installed.
    @ObservationIgnored private var installWanted = false
    /// Kit › Check for Updates… waits for Sparkle's answer.
    @ObservationIgnored private var menuCheck = false
    @ObservationIgnored private var expectedBytes: UInt64 = 0
    @ObservationIgnored private var receivedBytes: UInt64 = 0

    init(current: ReleaseVersion? = AppUpdater.releaseVersion(), readsReleases: Bool = AppUpdater.readsReleases(),
         engine: (any AppUpdateEngine)? = SparkleUpdateEngine.make(), effects: Effects = .live, defaults: UserDefaults = .standard) {
        self.current = current
        self.readsReleases = readsReleases
        self.engine = current == nil ? nil : engine
        self.effects = effects
        self.defaults = defaults
        betas = defaults.bool(forKey: Self.betasKey)
        self.engine?.attach(self)
    }

    /// The running bundle's version when it updates itself: Kit for Mac's
    /// release, or a test bundle that reads a feed on this Mac. Nil for
    /// every other development bundle and for one bound to a channel's home.
    static func releaseVersion(bundle: Bundle = .main) -> ReleaseVersion? {
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
        if readsReleases(bundle: bundle) || UpdateFeedPermission.feed(bundle: bundle) != nil {
            return ReleaseVersion(version, allowingBeta: true)
        }
        return nil
    }

    /// Whether bundle is Kit for Mac's release, which reads GitHub's
    /// release list.
    static func readsReleases(bundle: Bundle = .main) -> Bool {
        bundle.bundleIdentifier == UpdateFeedPermission.releaseIdentifier
            && bundle.object(forInfoDictionaryKey: DevHomeResolver.infoKey) == nil
    }

    /// Whether this build updates itself.
    var updates: Bool { engine != nil }

    /// The running release's notes on GitHub, or the releases list for a
    /// development build.
    var releaseNotesURL: URL {
        guard readsReleases, let current else { return KitReleases.releasesPage }
        return KitReleases.page(tag: ReleaseArtifact.app.rawValue + current.description)
    }

    /// Starts Sparkle's checks, and reads GitHub now and every two hours
    /// while the app runs.
    func start() {
        engine?.start()
        guard readsReleases, current != nil, schedule == nil else { return }
        schedule = Task { [weak self] in
            while !Task.isCancelled {
                _ = await self?.check()
                try? await Task.sleep(for: KitReleases.checkInterval)
            }
        }
    }

    /// Settings › Updates › Get beta updates. Turning it off never moves
    /// Kit back to an older version.
    func setBetas(_ on: Bool) {
        guard on != betas else { return }
        betas = on
        defaults.set(on, forKey: Self.betasKey)
        completeSince = nil
        engine?.channelsChanged()
        if readsReleases { Task { await check() } }
    }

    /// The channels Sparkle may offer besides releases.
    var channels: Set<String> { betas ? ["beta"] : [] }

    // MARK: GitHub

    /// Reads GitHub's release list once. Returns whether it lists a newer
    /// app release, or nil when the check failed. A failed check changes
    /// nothing.
    @discardableResult
    func check() async -> Bool? {
        if let checking { return await checking.value }
        let task = Task { await checkOnce() }
        checking = task
        let found = await task.value
        if checking == task { checking = nil }
        return found
    }

    private func checkOnce() async -> Bool? {
        guard readsReleases, let current else { return false }
        guard let data = try? await effects.fetchList(1), let first = try? KitReleasePage(data) else { return nil }
        newestCLI = first.releases(.cli).first
        let apps = first.releases(.app, betas: betas)
        if let installed = apps.first(where: { $0.version == current }) { installedRelease = installed }
        guard let newest = apps.first, newest.version > current else {
            releasesSince = []
            return false
        }
        releasesSince = await releases(since: current, newest: newest, first: first)
        // A release Sparkle offered before the list was read takes its notes.
        if let offered = state.release, let listed = releasesSince.first(where: { $0.version == offered.version }), listed != offered {
            state = state.with(listed)
        }
        return true
    }

    /// The releases newer than current, newest first. Kit reads further
    /// pages only while the list hasn't reached current's release, which
    /// GitHub may list after older ones, and not again
    /// while the newest release is the same. A page that fails ends the
    /// list there, and the next check tries again.
    private func releases(since current: ReleaseVersion, newest: KitRelease, first: KitReleasePage) async -> [KitRelease] {
        if let completeSince, completeSince.first?.tag == newest.tag { return completeSince }
        var apps = first.releases(.app, betas: betas)
        let (more, complete) = await morePages(after: first, until: { $0.contains { $0.version == current } }, found: apps)
        apps += more
        if let installed = apps.first(where: { $0.version == current }) { installedRelease = installed }
        var seen = Set<String>()
        let since = apps.filter { $0.version > current && seen.insert($0.tag).inserted }.sorted { $0.version > $1.version }
        if complete { completeSince = since }
        return since
    }

    /// Reads the pages after first until done says the releases found so
    /// far are enough, the list ends, or Kit has read its most pages.
    /// Returns the app releases on them, and false when a page failed.
    private func morePages(after first: KitReleasePage, until done: ([KitRelease]) -> Bool,
                           found: [KitRelease]) async -> ([KitRelease], Bool) {
        var all = found
        var more: [KitRelease] = []
        var page = first
        var number = 1
        while !done(all), page.count >= KitReleases.pageSize, number < KitReleases.maxPages {
            number += 1
            guard let data = try? await effects.fetchList(number), let next = try? KitReleasePage(data) else {
                return (more, false)
            }
            let apps = next.releases(.app, betas: betas)
            more += apps
            all += apps
            page = next
        }
        return (more, true)
    }

    /// This app's release with its notes, for Kit › Release Notes: the one
    /// a check listed, or one found now. Nil for a development build, when
    /// GitHub can't be reached, or when the release has no notes to show.
    func installedReleaseNotes() async -> KitRelease? {
        guard readsReleases, let current else { return nil }
        if installedRelease == nil {
            guard let data = try? await effects.fetchList(1), let first = try? KitReleasePage(data) else { return nil }
            let apps = first.releases(.app, betas: true)
            let (more, _) = await morePages(after: first, until: { $0.contains { $0.version == current } }, found: apps)
            if let found = (apps + more).first(where: { $0.version == current }) { installedRelease = found }
        }
        guard let installedRelease, !ReleaseNotes(markdown: installedRelease.notes).isEmpty else { return nil }
        return installedRelease
    }

    /// Kit › Release Notes: shows this app's notes in the frontmost session
    /// window, or opens them on GitHub when Kit can't show them.
    func showReleaseNotes(open: (URL) -> Void) async {
        guard let release = await installedReleaseNotes(), let window = frontWindow?() else {
            open(releaseNotesURL)
            return
        }
        releaseNotesPending = release
        window.makeKeyAndOrderFront(nil)
    }

    /// A session window shows the release notes the menu asked for.
    func releaseNotesShown() {
        releaseNotesPending = nil
    }

    // MARK: Asked by the user

    /// Kit › Check for Updates…: shows the sheet for an update, or says
    /// that Kit is up to date once Sparkle has checked.
    func checkFromMenu() {
        guard let engine, let current else {
            effects.alert("Updates are off for this build", "Development builds don’t check for updates.")
            return
        }
        if readsReleases { Task { await check() } }
        switch state {
        case .ready:
            present()
        case .available where reply != nil:
            present()
        case .updating(let release, _):
            downloading(release)
        default:
            // Sparkle can take a check while it shows nothing yet, and
            // drops it.
            guard engine.canCheck, !menuCheck else {
                effects.alert("Kit is checking for updates", "Kit \(current) shows what it finds when it’s done.")
                return
            }
            menuCheck = true
            engine.checkForUpdates()
        }
    }

    private func downloading(_ release: KitRelease) {
        effects.alert("Kit is downloading \(release.version)", "Kit asks to relaunch when it’s ready to install.")
    }

    /// A session window's chip shows the sheet the menu asked for.
    func sheetShown() {
        sheetPending = false
    }

    /// The sheet's Update and Try Again: downloads and verifies the update
    /// in the background.
    func update() {
        switch state {
        case .available, .failed: break
        default: return
        }
        guard let release = state.release else { return }
        state = .updating(release, progress: nil)
        if let reply = takeReply() {
            reply(.install)
        } else {
            installWanted = true
            engine?.checkForUpdates()
        }
    }

    /// The sheet's Later, or the sheet closing without a choice.
    func later() {
        takeReply()?(.later)
    }

    /// Relaunch to update: quits, installs the update, and opens the new
    /// app. Quitting asks first when terminals are busy; if that's
    /// cancelled, the update still installs when Kit quits.
    func relaunch() {
        guard case .ready = state else { return }
        if let relaunchNow {
            relaunchNow()
        } else if let retryQuit {
            retryQuit()
        } else if let reply = takeReply() {
            reply(.install)
        } else {
            installWanted = true
            engine?.checkForUpdates()
        }
    }

    private func takeReply() -> ((Choice) -> Void)? {
        defer { reply = nil }
        return reply
    }

    /// Shows the sheet in the frontmost session window, or says to open
    /// one.
    private func present() {
        guard let release = state.release else { return }
        if let window = frontWindow?() {
            sheetPending = true
            window.makeKeyAndOrderFront(nil)
        } else {
            effects.alert("Kit \(release.version) is available", "Open a Kit window to update.")
            later()
        }
    }

    // MARK: Told by Sparkle

    /// Sparkle found an update and asks what to do with it.
    func found(_ update: Found, reply: @escaping (Choice) -> Void) {
        let release = release(for: update)
        let fromMenu = menuCheck || update.userInitiated
        menuCheck = false
        if installWanted {
            installWanted = false
            state = update.stage == .installing ? .ready(release) : .updating(release, progress: nil)
            reply(.install)
            return
        }
        self.reply = reply
        state = update.stage == .installing ? .ready(release) : .available(release)
        if fromMenu { present() }
        if readsReleases { Task { await check() } }
    }

    /// Sparkle found nothing newer.
    func notFound() {
        installWanted = false
        switch state {
        case .available, .updating, .failed: state = .idle
        case .idle, .ready: break
        }
        if menuCheck, let current {
            menuCheck = false
            effects.alert("Kit is up to date", "Kit \(current) is the newest version.")
        }
    }

    /// Sparkle's update failed, or a check from the menu couldn't finish.
    func failed(_ failure: AppUpdateFailure) {
        installWanted = false
        let fromMenu = menuCheck
        menuCheck = false
        if let release = state.release {
            // A ready update that failed to install can't be relaunched.
            relaunchNow = nil
            retryQuit = nil
            reply = nil
            state = .failed(release, failure)
            if fromMenu { present() }
        } else if fromMenu {
            effects.alert("Kit couldn’t check for updates", failure.detail)
        }
    }

    func downloadStarted() {
        expectedBytes = 0
        receivedBytes = 0
        progress(nil)
    }

    func downloadExpects(_ bytes: UInt64) {
        expectedBytes = bytes
        progress(0)
    }

    func downloadReceived(_ bytes: UInt64) {
        receivedBytes += bytes
        guard expectedBytes > 0 else { return }
        progress(min(1, Double(receivedBytes) / Double(expectedBytes)))
    }

    /// Unpacking and verifying the download.
    func unpacking() {
        progress(nil)
    }

    private func progress(_ fraction: Double?) {
        guard let release = state.release else { return }
        // Redraw at whole percents.
        let rounded = fraction.map { ($0 * 100).rounded(.down) / 100 }
        if state != .updating(release, progress: rounded) { state = .updating(release, progress: rounded) }
    }

    /// The update Kit asked for is verified; Relaunch to update answers.
    func readyToRelaunch(reply: @escaping (Choice) -> Void) {
        guard let release = state.release else {
            reply(.later)
            return
        }
        state = .ready(release)
        self.reply = reply
    }

    /// Sparkle downloaded and verified an update in the background. It
    /// installs when Kit quits, or now through relaunch.
    func readyOnQuit(_ update: Found, relaunch: @escaping () -> Void) {
        state = .ready(release(for: update))
        relaunchNow = relaunch
        if readsReleases { Task { await check() } }
    }

    /// Sparkle asked Kit to quit to install. When Kit didn't quit, retry
    /// asks again.
    func installing(quit: Bool, retry: @escaping () -> Void) {
        if !quit { retryQuit = retry }
    }

    /// Sparkle's session ended: its question, if any, is gone.
    func sessionEnded() {
        reply = nil
        retryQuit = nil
        menuCheck = false
        if case .updating(let release, _) = state { state = .available(release) }
    }

    /// Check for Updates… while Sparkle shows an update: show it.
    func showOffer() {
        if case .updating(let release, _) = state {
            downloading(release)
        } else {
            present()
        }
    }

    /// The release GitHub lists for an update Sparkle found, or one with the
    /// feed's notes.
    private func release(for update: Found) -> KitRelease {
        if let listed = releasesSince.first(where: { $0.version == update.version }) { return listed }
        if let offered = state.release, offered.version == update.version { return offered }
        let tag = ReleaseArtifact.app.rawValue + update.version.description
        return KitRelease(tag: tag, version: update.version, notes: update.notes, url: KitReleases.page(tag: tag),
                          publishedAt: nil, assets: [])
    }
}

/// Why an update didn't install, as the update sheet says it. The installed
/// app is unchanged.
struct AppUpdateFailure: Equatable, Sendable {
    /// What went wrong, in one sentence.
    let title: String
    /// What to do about it.
    let detail: String

    /// Sparkle's error domain.
    static let sparkleDomain = "SUSparkleErrorDomain"

    init(title: String, detail: String) {
        (self.title, self.detail) = (title, detail)
    }

    /// Sparkle's error, for the app in folder.
    init(domain: String, code: Int, description: String, folder: String) {
        let yourself = "Try again, or download the release yourself."
        guard domain == Self.sparkleDomain else {
            self.init(title: "The download didn’t finish.", detail: "\(description) \(yourself)")
            return
        }
        switch code {
        case 1003, 1005:
            self.init(title: "Kit is running from a temporary location.",
                      detail: "Move Kit to Applications, open it from there, and try again.")
        case 1000, 1002, 1004:
            self.init(title: "Kit couldn’t read its update feed.", detail: "Try again later, or download the release yourself.")
        case 2000, 2001:
            self.init(title: "The download didn’t finish.", detail: yourself)
        case 3000:
            self.init(title: "Kit couldn’t open the download.", detail: "Try again later, or download the release yourself.")
        case 2, 3001, 3002, 4009:
            self.init(title: "The download isn’t signed by Kit.", detail: "Kit only installs updates signed with its key. \(yourself)")
        case 4001, 4007, 4008:
            self.init(title: "Kit wasn’t allowed to replace the installed app.",
                      detail: "Replacing it in \(folder) needs an administrator’s permission. Try again and allow it, or download the release yourself.")
        case 4012:
            self.init(title: "Kit can’t change \(folder).",
                      detail: "Move Kit to a folder you can change, such as Applications, or download the release yourself.")
        default:
            self.init(title: "Kit couldn’t install the update.", detail: "\(description) \(yourself)")
        }
    }
}

extension AppUpdater.Effects {
    static var live: Self {
        Self(fetchList: { try await KitReleases.fetchList(page: $0) },
             alert: { title, message in
                 let alert = NSAlert()
                 alert.messageText = title
                 alert.informativeText = message
                 alert.runModal()
             })
    }
}
