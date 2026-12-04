import AppKit
import ImageIO
import Observation

/// Something a browser tab asks of the workspace holding it.
enum BrowserTabRequest {
    /// The page opened a window: show `tab` beside the one that opened it.
    case openTab(BrowserTab)
    /// The person asked to open a link in a new tab beside this one, from
    /// a page that sends `referrer`, brought to the front when `select` is true.
    case openLink(URL, referrer: URL?, select: Bool)
    /// The page asked to close.
    case close
    /// The tab, opened from another, only downloaded a file: close it
    /// without stopping the download, which reports as usual.
    case closeKeepingDownload
    case downloadFinished(file: URL, source: URL?)
    case downloadFailed(filename: String, message: String)
}

/// Takes an authorization's redirect from a browser tab's page in place of
/// loading it. `receive` returns false when the redirect is no longer wanted,
/// and the page then loads it.
struct BrowserRedirectReceiver {
    let redirect: AuthorizationRedirect
    let receive: @MainActor (URL) -> Bool
}

/// Why a browser tab shows Kit's message instead of a page.
struct BrowserFailure: Equatable {
    let title: String
    let detail: String
    /// What Try again loads; nil when there's nothing to retry.
    let retry: URL?
}

/// Who opened a browser tab: the person, or the agent through a tool or a
/// page it asked to open.
enum BrowserTabOpener: String { case user, agent }

/// Where the agent pointer is over a tab's page, in the page view's points
/// from its top-left corner. `presses` counts the presses it has played.
struct AgentPointer: Equatable {
    var location: CGPoint
    var presses = 0
    var visible = true
}

/// A failure the browser agent reports to the model.
struct BrowserAgentError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One browser tab: its address and page state, and the engine drawing it.
/// The engine is created when the page is first loaded or shown, so a tab
/// restored in a background session costs nothing until it's seen.
@MainActor @Observable
final class BrowserTab: Identifiable {
    let id: UUID
    /// The address the tab shows and restores: the page's, or the one that
    /// failed to load. Nil for a new, blank tab.
    private(set) var url: URL?
    private(set) var page = BrowserPageState()
    private(set) var favicon: NSImage?
    private(set) var failure: BrowserFailure?
    /// Increments when the address field should take the keyboard.
    private(set) var addressFocusRequest = 0
    /// The latest request a shown address field has answered.
    @ObservationIgnored private var answeredAddressFocusRequest = 0
    @ObservationIgnored private var engine: (any BrowserEngine)?
    @ObservationIgnored private let makeEngine: @MainActor () -> any BrowserEngine
    /// Loads waiting for the engine, as for a restored tab.
    @ObservationIgnored private var pending: URL?
    @ObservationIgnored var onRequest: (@MainActor (BrowserTabRequest) -> Void)?
    /// Receives an authorization's redirect; the tab closes once it has.
    @ObservationIgnored var redirectReceiver: BrowserRedirectReceiver?
    @ObservationIgnored var opener = BrowserTabOpener.user
    /// The tab whose link or window opened this one, if it's still open
    /// beside it, so tabs it opens next follow this one in order.
    @ObservationIgnored var openedFrom: UUID?
    /// Counts the person's copies of the tab's address, so the address
    /// field can confirm each briefly.
    private(set) var addressCopies = 0
    /// How long the address field confirms a copy.
    static let copyConfirmation: Duration = .milliseconds(1500)
    @ObservationIgnored private var closed = false
    /// The page's dialog or file chooser waiting for an answer, if any.
    private(set) var pageDialog: BrowserPageDialog?
    /// The download waiting for the person to allow it, if any.
    private(set) var waitingDownload: BrowserDownloadRequest?
    /// The agent pointer, while the agent is acting on the page.
    private(set) var agentPointer: AgentPointer?
    @ObservationIgnored private var pointerFade: Task<Void, Never>?
    /// How long the pointer stays after the agent's last action.
    static let pointerLinger: Duration = .seconds(2)
    /// Annotate mode, while it's on.
    private(set) var annotation: BrowserAnnotationSession?
    private(set) var screenshot: BrowserScreenshotSession?
    private(set) var lastScreenshot: BrowserScreenshotSession?

    init(id: UUID = UUID(), url: URL? = nil, makeEngine: @escaping @MainActor () -> any BrowserEngine) {
        self.id = id
        self.url = url
        self.pending = url
        self.makeEngine = makeEngine
    }

    /// A tab for a window a page opened, already loading in `engine`.
    init(adopting engine: any BrowserEngine, makeEngine: @escaping @MainActor () -> any BrowserEngine) {
        id = UUID()
        self.makeEngine = makeEngine
        attach(engine)
        page = engine.state
        url = engine.state.url
    }

    /// The tab's title: the page's, then its host, then "New tab".
    var title: String {
        if failure == nil, !page.title.isEmpty { return page.title }
        if let url { return BrowserAddress.hostLabel(url) }
        return "New tab"
    }

    var loading: Bool { page.loading && failure == nil }

    /// The page's view, creating the engine. A waiting load starts after
    /// the view update that asked for it.
    var view: NSView {
        let engine = liveEngine
        if let pending {
            self.pending = nil
            Task { @MainActor [weak self] in
                guard let self, self.engine === engine, self.url == pending else { return }
                engine.load(pending)
            }
        }
        return engine.view
    }

    /// Loads what the address field holds. Text that isn’t a web address or
    /// a file shows Kit's message instead.
    func navigate(_ input: String) {
        guard let url = BrowserAddress.url(from: input) else {
            let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            cancelScreenshot()
            failure = BrowserFailure(title: "Can’t open ‘\(text)’", detail: "That isn’t a web address or a file.", retry: nil)
            return
        }
        load(url)
    }

    /// Loads `url`, telling its site the page that linked to it, if any.
    func load(_ url: URL, referrer: URL? = nil) {
        cancelScreenshot()
        pending = nil
        self.url = url
        failure = nil
        favicon = nil
        liveEngine.load(url, referrer: referrer)
    }

    func goBack() { engine?.goBack() }
    func goForward() { engine?.goForward() }

    /// Takes `step` as the toolbar's Back or Forward button would, when
    /// that button is enabled; otherwise nothing happens. A mouse's back
    /// and forward buttons step this way.
    func take(_ step: BrowserHistoryStep) {
        switch step {
        case .back: if page.canGoBack { goBack() }
        case .forward: if page.canGoForward { goForward() }
        }
    }

    func stop() { engine?.stop() }

    func reload() {
        if let retry = failure?.retry { load(retry); return }
        guard let url else { return }
        if pending != nil { load(url) } else { liveEngine.reload() }
    }

    func requestAddressFocus() { addressFocusRequest += 1 }

    /// What Copy Address copies: the address the field shows, without a
    /// user name or password. Nil for a blank tab.
    var copyableAddress: String? {
        url.map { BrowserAddress.withoutCredentials($0).absoluteString }
    }

    /// Copies the tab's address, as the field shows it, to `pasteboard`,
    /// and says so to VoiceOver, as the field's confirmation can't.
    func copyAddress(to pasteboard: NSPasteboard = .general) {
        guard let address = copyableAddress else { return }
        pasteboard.clearContents()
        pasteboard.setString(address, forType: .string)
        addressCopies += 1
        AccessibilityAnnouncement.post("Address copied")
    }

    /// Lays out a page that hasn't been shown at a typical pane's size, so
    /// it loads as it would be seen until a host sizes it.
    func sizeUnshownPage() {
        let view = liveEngine.view
        if view.frame.isEmpty { view.frame = NSRect(origin: .zero, size: Self.unshownPageSize) }
    }

    /// Whether a request for the address field is still unanswered; it's
    /// answered by asking, so a field shown again doesn't repeat it.
    func takeAddressFocusRequest() -> Bool {
        guard addressFocusRequest > answeredAddressFocusRequest else { return false }
        answeredAddressFocusRequest = addressFocusRequest
        return true
    }

    // MARK: Agent

    /// The engine, created and loading any waiting address, for the agent.
    /// A restored tab that hasn't been shown starts its load now, since the
    /// agent may read it before anything shows it. A closed tab has none.
    func agentEngine() throws -> any BrowserEngine {
        guard !closed else { throw BrowserAgentError("The tab was closed. Call browser__tabs for the tabs open now.") }
        let engine = liveEngine
        // The agent may read a page never shown.
        sizeUnshownPage()
        if let pending {
            self.pending = nil
            engine.load(pending)
        }
        return engine
    }

    /// Whether a restored address is waiting for the page to be created.
    var loadPending: Bool { pending != nil }
    /// The size the agent lays out a page that hasn't been shown at.
    static let unshownPageSize = CGSize(width: 1280, height: 800)

    /// Whether the page's view is in a window on screen.
    var onScreen: Bool {
        guard let view = engine?.view, let window = view.window else { return false }
        return window.isVisible && !view.isHiddenOrHasHiddenAncestor
    }

    /// Shows the agent pointer moving to `location`. It appears at the
    /// page's centre the first time.
    func moveAgentPointer(to location: CGPoint, in size: CGSize) {
        guard location.x.isFinite, location.y.isFinite else { return }
        pointerFade?.cancel()
        let clamped = CGPoint(x: min(max(location.x, 0), max(size.width, 0)), y: min(max(location.y, 0), max(size.height, 0)))
        if var pointer = agentPointer, pointer.visible {
            pointer.location = clamped
            agentPointer = pointer
        } else {
            agentPointer = AgentPointer(location: clamped)
        }
    }

    /// Plays the agent pointer's press where it is.
    func pressAgentPointer() {
        guard agentPointer != nil else { return }
        pointerFade?.cancel()
        agentPointer?.presses += 1
    }

    /// Hides the agent pointer after it has lingered.
    func releaseAgentPointer() {
        pointerFade?.cancel()
        guard agentPointer != nil else { return }
        pointerFade = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.pointerLinger)
            guard !Task.isCancelled else { return }
            self?.agentPointer?.visible = false
        }
    }

    // MARK: Annotation

    /// Whether Annotate mode can start: the tab shows a page.
    var canAnnotate: Bool { url != nil && failure == nil && !closed }

    /// Turns Annotate mode on or off.
    func toggleAnnotating() {
        if annotation != nil { stopAnnotating() } else { startAnnotating() }
    }

    func startAnnotating() {
        guard annotation == nil, canAnnotate else { return }
        cancelScreenshot()
        annotation = BrowserAnnotationSession(engine: liveEngine)
    }

    /// Ends Annotate mode; the page lets go of what it outlined.
    func stopAnnotating() {
        annotation?.end()
        annotation = nil
    }

    // MARK: Screenshot

    var canScreenshot: Bool { canAnnotate && !loading && pageDialog == nil && waitingDownload == nil }

    func startScreenshot() {
        guard canScreenshot, screenshot == nil else { return }
        stopAnnotating()
        screenshot = BrowserScreenshotSession(engine: liveEngine)
    }

    func cancelScreenshot() {
        screenshot?.end()
        screenshot = nil
    }

    func captureScreenshot(_ target: BrowserScreenshotSession.Target) async -> Bool {
        guard let active = screenshot else { return false }
        await active.capture(target)
        guard screenshot === active, active.state == .finished else { return false }
        lastScreenshot = active
        screenshot = nil
        return true
    }

    /// Stops the page before the tab is closed.
    func close() {
        stopAnnotating()
        cancelScreenshot()
        lastScreenshot = nil
        closed = true
        pointerFade?.cancel()
        engine?.close()
        engine = nil
        onRequest = nil
        redirectReceiver = nil
    }

    private var liveEngine: any BrowserEngine {
        if let engine { return engine }
        let engine = makeEngine()
        attach(engine)
        return engine
    }

    private func attach(_ engine: any BrowserEngine) {
        self.engine = engine
        engine.onEvent = { [weak self] event in self?.handle(event) }
        engine.interceptsNavigation = { [weak self] url in self?.intercept(url) ?? false }
    }

    /// Hands a page's redirect to the tab's receiver instead of loading it,
    /// then closes the tab, after the engine has stopped the navigation.
    private func intercept(_ url: URL) -> Bool {
        guard let receiver = redirectReceiver, receiver.redirect.matches(url) else { return false }
        redirectReceiver = nil
        guard receiver.receive(url) else { return false }
        Task { @MainActor [weak self] in self?.onRequest?(.close) }
        return true
    }

    /// Decodes a site's icon at tab size only, so a large or hostile image
    /// is never fully decoded.
    static func icon(from data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 64,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: 16, height: 16))
    }

    private func handle(_ event: BrowserEngineEvent) {
        switch event {
        case .changed(let state):
            if state.loading && !page.loading { cancelScreenshot() }
            if page != state { page = state }
            if let next = state.url, next != url, failure == nil || state.loading { url = next }
        case .committed:
            failure = nil
            annotation?.pageChanged()
            cancelScreenshot()
            if let next = engine?.state.url, next.host() != url?.host() { favicon = nil }
        case .failed(let failed, let message):
            let target = failed ?? url
            url = target
            failure = BrowserFailure(title: "Can’t reach " + (target.map(BrowserAddress.hostLabel) ?? "the page"),
                                     detail: message, retry: target)
            stopAnnotating()
            cancelScreenshot()
        case .favicon(let data):
            if let image = Self.icon(from: data) { favicon = image }
        case .openedWindow(let child):
            // Without a workspace to show it, the window is refused.
            guard let onRequest else { child.close(); return }
            let tab = BrowserTab(adopting: child, makeEngine: makeEngine)
            tab.opener = opener
            onRequest(.openTab(tab))
        case .openLink(let url, let referrer, let select):
            onRequest?(.openLink(url, referrer: referrer, select: select))
        case .closeRequested:
            onRequest?(.close)
        case .onlyDownloaded:
            // A tab another opened for a file has nothing to show, as in
            // Safari; one the person opened keeps the address they asked for.
            if openedFrom != nil { onRequest?(.closeKeepingDownload) }
        case .downloadFinished(let file, let source):
            onRequest?(.downloadFinished(file: file, source: source))
        case .downloadFailed(let filename, let message):
            onRequest?(.downloadFailed(filename: filename, message: message))
        case .dialogChanged(let dialog):
            if dialog != nil { cancelScreenshot() }
            pageDialog = dialog
        case .downloadWaiting(let request):
            if request != nil { cancelScreenshot() }
            waitingDownload = request
        case .historyButton(let step):
            take(step)
        }
    }
}
