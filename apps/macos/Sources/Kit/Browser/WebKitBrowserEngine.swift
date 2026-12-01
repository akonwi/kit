import AppKit
import WebKit

/// The browser engine, drawn by WebKit. This file is the only one in Kit that
/// uses WebKit. Cookies and site data persist across launches in Kit's own
/// store, separate from Safari's.
@MainActor final class WebKitBrowserEngine: NSObject, BrowserEngine {
    private let webView: KitWebView
    private var observations: [NSKeyValueObservation] = []
    private var faviconTask: Task<Void, Never>?
    private var downloadSources: [ObjectIdentifier: URL] = [:]
    private var downloadFiles: [ObjectIdentifier: URL] = [:]
    /// Whether a page has ever been shown, as a navigation committed.
    private var committedAPage = false
    /// Whether the page's process has been restarted since the last commit.
    private var restartedSinceCommit = false
    /// The person chose to stop this page's alerts, confirms, and prompts.
    private var dialogsSuppressed = false
    /// The person chose to stop this page's downloads they didn't ask for.
    private var downloadsSuppressed = false
    /// Where downloads are saved.
    private let downloadFolder: URL
    /// Whether the main frame's navigation in progress came from the person,
    /// so a download it turns into may start. Redirects keep it; a committed
    /// page or a failure ends it.
    private var userNavigation = false
    /// Kit's own controls started the next navigation.
    private var explicitNavigation = false
    private(set) var state = BrowserPageState()
    /// The page dialog or file chooser waiting for an answer.
    private var waiting: WaitingAnswer?
    /// The download the person didn't ask for, waiting for their answer.
    private var waitingDownload: WaitingAnswer?
    /// Counts the pages shown and the engine's close, so an answer that
    /// arrives after the page it was for has gone doesn't count.
    private var generation = 0
    /// Waits for another sheet on the window to end, to show a waiting one.
    private var sheetEndObserver: (any NSObjectProtocol)?
    var pageDialog: BrowserPageDialog? {
        if case .dialog(let dialog, _) = waiting?.question { return dialog }
        return nil
    }
    /// Numbers native events, as the window server would.
    private var inputEvents = 0
    var onEvent: (@MainActor (BrowserEngineEvent) -> Void)?
    var interceptsNavigation: (@MainActor (URL) -> Bool)?
    var view: NSView { webView }

    /// Safari's user agent suffix, with the installed Safari's version: the
    /// page is drawn by the same system WebKit. "Safari/605.1.15" is frozen
    /// in every Safari's user agent.
    static let userAgentSuffix = "Version/\(installedSafariVersion() ?? "18.0") Safari/605.1.15"

    /// The installed Safari's major and minor version, such as "26.0".
    nonisolated static func installedSafariVersion(
        bundle: URL = URL(filePath: "/Applications/Safari.app", directoryHint: .isDirectory)) -> String? {
        guard let version = Bundle(url: bundle)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        else { return nil }
        let parts = version.split(separator: ".").prefix(2)
        guard let major = parts.first, major.allSatisfy(\.isNumber) else { return nil }
        let minor = parts.count > 1 && parts.last!.allSatisfy(\.isNumber) ? parts.last! : "0"
        return "\(major).\(minor)"
    }

    /// Kit's engine with its persistent store.
    static func make() -> any BrowserEngine { make(downloadingTo: BrowserDownloads.folder) }

    /// Kit's engine, saving downloads in `folder`.
    static func make(downloadingTo folder: URL) -> any BrowserEngine {
        WebKitBrowserEngine(configuration: nil, downloadFolder: folder)
    }

    /// An engine for a new page, or for a window a page opened when
    /// `configuration` is WebKit's.
    private init(configuration: WKWebViewConfiguration?, downloadFolder: URL) {
        self.downloadFolder = downloadFolder
        let configuration = configuration ?? {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .default()
            configuration.preferences.isElementFullscreenEnabled = true
            // Identify as Safari so sites don't serve a reduced page.
            configuration.applicationNameForUserAgent = Self.userAgentSuffix
            // A window a page opens shares this, so its links are seen too.
            configuration.userContentController.addUserScript(WKUserScript(
                source: Self.fileLinkScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Self.fileWorld))
            configuration.userContentController.add(FileLinkMessages(), contentWorld: Self.fileWorld,
                                                    name: FileLinkMessages.name)
            return configuration
        }()
        webView = KitWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isInspectable = true
        webView.windowChanged = { [weak self] in self?.showWaitingSheet() }
        webView.historyButtonClicked = { [weak self] in self?.emit(.historyButton($0)) }
        webView.fileLinkActivated = { [weak self] in self?.openFileLink($0, newTab: $1, select: $2) }
        observe()
    }

    // Navigations from Kit's own controls are the person's.
    func load(_ url: URL, referrer: URL?) {
        explicitNavigation = true
        // A local page may read the files in its folder, as its styles,
        // scripts, images, and links to its neighbors need, and no others.
        if BrowserAddress.isLocalFile(url) {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            return
        }
        var request = URLRequest(url: url)
        if let referrer { request.setValue(referrer.absoluteString, forHTTPHeaderField: "Referer") }
        webView.load(request)
    }
    func goBack() { explicitNavigation = true; webView.goBack() }
    func goForward() { explicitNavigation = true; webView.goForward() }
    func reload() {
        explicitNavigation = true
        // After a failed first load there is no page to reload.
        if webView.url == nil, let url = state.url { load(url) } else { webView.reload() }
    }
    func stop() { webView.stopLoading() }

    func close() {
        // A page closing with a dialog or download waiting gets its cancel.
        if let waiting { finish(waiting, PageDialogAnswer(accept: false)) }
        if let waitingDownload { finish(waitingDownload, PageDialogAnswer(accept: false)) }
        generation += 1
        if let sheetEndObserver { NotificationCenter.default.removeObserver(sheetEndObserver) }
        sheetEndObserver = nil
        faviconTask?.cancel()
        observations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        onEvent = nil
        interceptsNavigation = nil
    }

    private func observe() {
        let update: @MainActor (WebKitBrowserEngine) -> Void = { $0.publish() }
        func watch<Value>(_ path: KeyPath<KitWebView, Value>) -> NSKeyValueObservation {
            webView.observe(path, options: []) { [weak self] _, _ in
                MainActor.assumeIsolated { if let self { update(self) } }
            }
        }
        observations = [watch(\.url), watch(\.title), watch(\.isLoading), watch(\.estimatedProgress),
                        watch(\.canGoBack), watch(\.canGoForward)]
    }

    private func publish() {
        var next = state
        // A failed load clears the view's URL; the tab keeps the address.
        if let url = webView.url { next.url = url }
        next.title = webView.title ?? ""
        next.loading = webView.isLoading
        next.progress = webView.estimatedProgress
        next.canGoBack = webView.canGoBack
        next.canGoForward = webView.canGoForward
        guard next != state else { return }
        state = next
        onEvent?(.changed(next))
    }

    private func emit(_ event: BrowserEngineEvent) { onEvent?(event) }

    // MARK: Favicons

    private static let faviconScript = """
        (() => {
          const links = [...document.querySelectorAll('link[rel]')].filter(link => {
            const rel = link.rel.toLowerCase().split(/\\s+/);
            return link.href && (rel.includes('icon') || rel.includes('apple-touch-icon'));
          });
          const icon = links.find(link => link.rel.toLowerCase().split(/\\s+/).includes('icon'));
          return (icon || links[0] || {}).href || '';
        })()
        """

    /// Icons are fetched outside WebKit, so only web addresses, with a size
    /// and time limit, no cookies, and only the page's origin as referrer.
    private nonisolated static let faviconSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
    private nonisolated static let faviconLimit = 256 * 1024

    private func loadFavicon() {
        faviconTask?.cancel()
        guard let page = webView.url, BrowserAddress.isWeb(page) else { return }
        faviconTask = Task { [weak self] in
            let declared = try? await self?.webView.evaluateJavaScript(Self.faviconScript) as? String
            let url = declared.flatMap { $0.isEmpty ? nil : URL(string: $0) } ?? URL(string: "/favicon.ico", relativeTo: page)
            guard let url = url?.absoluteURL, BrowserAddress.isWeb(url), !Task.isCancelled,
                  let data = await Self.fetchIcon(url, referrer: page), !Task.isCancelled,
                  let self, self.webView.url?.host() == page.host() else { return }
            self.emit(.favicon(data))
        }
    }

    private nonisolated static func fetchIcon(_ url: URL, referrer page: URL) async -> Data? {
        var request = URLRequest(url: url)
        var origin = URLComponents()
        origin.scheme = page.scheme
        origin.host = page.host()
        origin.port = page.port
        if let referrer = origin.string { request.setValue(referrer + "/", forHTTPHeaderField: "Referer") }
        guard let (bytes, response) = try? await faviconSession.bytes(for: request),
              (response as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? false,
              response.expectedContentLength <= Int64(faviconLimit) else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > faviconLimit { return nil }
            }
        } catch { return nil }
        return data
    }
}

// MARK: Navigation

extension WebKitBrowserEngine: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if let link = newTabLink(for: action) {
            emit(.openLink(link.url, referrer: link.referrer, select: link.select))
            return .cancel
        }
        let mainFrame = action.targetFrame?.isMainFrame != false
        let explicit = mainFrame && explicitNavigation
        // Real input, not the navigation's type: a script can click a link.
        let clicked = self.webView.recentlyInteracted || explicit
        if mainFrame {
            explicitNavigation = false
            if clicked { userNavigation = true }
            // WebKit asks again for each redirect, so a redirect is seen
            // before its address is requested.
            if let url = action.request.url, interceptsNavigation?(url) == true { return .cancel }
        }
        if action.shouldPerformDownload {
            if clicked { return .download }
            return await allowsDownload(BrowserDownloadRequest(site: Self.host(of: action.sourceFrame))) ? .download : .cancel
        }
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .allow }
        guard !["http", "https", "about", "blob", "data", "javascript"].contains(scheme) else { return .allow }
        // A local file opens from Kit, its history, or another local page,
        // within the folders WebKit lets that page read.
        if scheme == "file" {
            let fromLocalPage = Self.sourceURL(of: action).map(BrowserAddress.isLocalFile) == true
            return explicit || fromLocalPage || [.backForward, .reload].contains(action.navigationType) ? .allow : .cancel
        }
        // Mail, phone, and app links open in the apps that handle them, but
        // only when clicked in a shown page, and after asking.
        guard self.webView.recentlyInteracted, action.targetFrame?.isMainFrame != false,
              webView.window != nil, let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return .cancel }
        let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        if await BrowserDialogs.confirmOpen(in: name, from: webView.url.map(BrowserAddress.hostLabel) ?? "", in: webView) {
            NSWorkspace.shared.open(url)
        }
        return .cancel
    }

    /// The middle button in a navigation's buttons. WebKit gives them as a
    /// mask, as `NSEvent.pressedMouseButtons` does, not a button number.
    static let middleButton = 1 << 2

    /// The web link and the new tab's focus, when the person activated a
    /// link asking for a new tab, as by ⌘-clicking it. A link the person
    /// didn't just use, as a page's script clicks, or one that downloads,
    /// goes ahead as usual. Each use of the page opens one tab at most.
    private func newTabLink(for action: WKNavigationAction) -> (url: URL, referrer: URL?, select: Bool)? {
        guard action.navigationType == .linkActivated, !action.shouldPerformDownload,
              let url = action.request.url, Self.opensInTab(url, from: action),
              case .newTab(let select) = BrowserLinkDisposition(modifiers: action.modifierFlags,
                                                                middleButton: action.buttonNumber & Self.middleButton != 0),
              webView.takeLinkGesture() else { return nil }
        // WebKit has already applied the page's referrer policy.
        let referrer = action.request.value(forHTTPHeaderField: "Referer").flatMap(URL.init(string:))
        return (url, referrer, select)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        guard !response.canShowMIMEType || disposition.lowercased().hasPrefix("attachment") else { return .allow }
        // A download the person asked for starts: from a navigation they
        // began, or just after they used the page. Others wait for them to
        // allow it, with the response held, so nothing is requested twice.
        guard (response.isForMainFrame && userNavigation) || self.webView.recentlyInteracted else {
            let name = response.response.suggestedFilename.flatMap { $0.lowercased() == "unknown" ? nil : $0 }
            let request = BrowserDownloadRequest(site: response.response.url.map(BrowserAddress.hostLabel) ?? "",
                                                 filename: name.map(BrowserDownloads.sanitized))
            return await allowsDownload(request) ? .download : .cancel
        }
        return .download
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        adopt(download, source: navigationAction.request.url)
        if !committedAPage { emit(.onlyDownloaded) }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        adopt(download, source: navigationResponse.response.url)
        if !committedAPage { emit(.onlyDownloaded) }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committedAPage = true
        userNavigation = false
        // The person's use of the page that left can't open the next one's links.
        self.webView.endLinkGesture()
        restartedSinceCommit = false
        dialogsSuppressed = false
        downloadsSuppressed = false
        generation += 1
        // A download still waiting belongs to the page that left.
        if let waitingDownload { finish(waitingDownload, PageDialogAnswer(accept: false)) }
        emit(.committed)
        publish()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        publish()
        loadFavicon()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        fail(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        fail(error)
    }

    /// A page whose process ends is reloaded once; if it ends again before
    /// another page commits, the tab shows a failure with Try again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard restartedSinceCommit else {
            restartedSinceCommit = true
            webView.reload()
            return
        }
        emit(.failed(url: webView.url ?? state.url, message: "The page stopped working."))
    }

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
               NSURLAuthenticationMethodNTLM].contains(space.authenticationMethod) else {
            return (.performDefaultHandling, nil)
        }
        let host = space.port == 0 || space.port == 80 || space.port == 443 ? space.host : "\(space.host):\(space.port)"
        guard let login = await BrowserDialogs.credentials(host: host, realm: space.realm,
            secure: space.receivesCredentialSecurely, failed: challenge.previousFailureCount > 0, in: webView) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, URLCredential(user: login.user, password: login.password, persistence: .forSession))
    }

    /// Reports a failure, unless the load was cancelled or became a download.
    private func fail(_ error: any Error) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        // WebKit's "frame load interrupted": a navigation turned into a download
        // or was stopped by the tab.
        if error.domain == "WebKitErrorDomain" && error.code == 102 { return }
        userNavigation = false
        self.webView.endLinkGesture()
        // Report the address that failed, before the view falls back to the
        // previous page's; the tab keeps its own address when there is none.
        emit(.failed(url: error.userInfo[NSURLErrorFailingURLErrorKey] as? URL, message: error.localizedDescription))
        publish()
    }
}

// MARK: Local files

extension WebKitBrowserEngine {
    /// Kit's scripts for local pages run here, apart from the page's own.
    fileprivate static let fileWorld = WKContentWorld.world(name: "kit.browser-files")

    /// Tells Kit when the person clicks a link from a local page to a file
    /// outside the page's folder, which WebKit would refuse, as the page may
    /// read only its own folder. Kit opens the file instead, letting it read
    /// its own folder. Only real clicks count, and only links the page
    /// didn't handle; a page's script can't navigate outside its folder.
    fileprivate static let fileLinkScript = """
        (() => {
          if (location.protocol !== 'file:') return;
          const folder = location.href.replace(/[?#].*$/, '').replace(/[^/]*$/, '');
          const follow = event => {
            if (!event.isTrusted || event.defaultPrevented || (event.button !== 0 && event.button !== 1)) return;
            const link = event.target instanceof Element ? event.target.closest('a[href], area[href]') : null;
            if (!link || link.hasAttribute('download')) return;
            let url;
            try { url = new URL(link.href, location.href); } catch { return; }
            if (url.protocol !== 'file:' || url.href.startsWith(folder)) return;
            event.preventDefault();
            const newTab = event.metaKey || event.button === 1;
            window.webkit.messageHandlers.\(FileLinkMessages.name).postMessage(
              { url: url.href, newTab, select: !event.shiftKey });
          };
          addEventListener('click', follow);
          addEventListener('auxclick', follow);
        })();
        """

    /// The URL of the page an action comes from, if WebKit names one.
    fileprivate static func sourceURL(of action: WKNavigationAction) -> URL? {
        // WebKit may give no source frame, though Swift's type says it always does.
        let frame: WKFrameInfo? = action.sourceFrame
        return frame?.request.url
    }

    /// Whether a link to `url` may open in a new tab: a web address, or a
    /// local file linked from a local page.
    fileprivate static func opensInTab(_ url: URL, from action: WKNavigationAction) -> Bool {
        BrowserAddress.isWeb(url)
            || (BrowserAddress.isLocalFile(url) && sourceURL(of: action).map(BrowserAddress.isLocalFile) == true)
    }

    /// Opens a file a local page's link names outside the page's folder.
    fileprivate func openFileLink(_ url: URL, newTab: Bool, select: Bool) {
        guard let page = webView.url, BrowserAddress.isLocalFile(page), BrowserAddress.isLocalFile(url) else { return }
        if newTab {
            guard webView.takeLinkGesture() else { return }
            emit(.openLink(url, referrer: nil, select: select))
        } else {
            load(url, referrer: nil)
        }
    }
}

/// Receives the file link script's messages, for the view that sent each.
private final class FileLinkMessages: NSObject, WKScriptMessageHandler {
    static let name = "kitFileLink"

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard message.world.name == WebKitBrowserEngine.fileWorld.name, message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any], let raw = body["url"] as? String,
                  let url = URL(string: raw), let view = message.webView as? KitWebView else { return }
            view.fileLinkActivated?(url, body["newTab"] as? Bool == true, body["select"] as? Bool != false)
        }
    }
}

// MARK: Windows and page dialogs

extension WebKitBrowserEngine: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // The link menu's Open Link in New Tab opens it behind, as ⇧⌘-click does.
        if self.webView.takeBackgroundLinkRequest(), let url = action.request.url, Self.opensInTab(url, from: action) {
            let referrer = action.request.value(forHTTPHeaderField: "Referer").flatMap(URL.init(string:))
            emit(.openLink(url, referrer: referrer, select: false))
            return nil
        }
        // A link that opens a window, ⌘-clicked, opens as any ⌘-clicked link does.
        if let link = newTabLink(for: action) {
            emit(.openLink(link.url, referrer: link.referrer, select: link.select))
            return nil
        }
        let child = WebKitBrowserEngine(configuration: configuration, downloadFolder: downloadFolder)
        // A window the person's click opened carries the click, so the
        // download it may turn into is theirs.
        child.webView.carryActivation(from: self.webView)
        emit(.openedWindow(child))
        // A window no tab took must not be given to the page.
        return child.onEvent == nil ? nil : child.webView
    }

    func webViewDidClose(_ webView: WKWebView) { emit(.closeRequested) }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        guard !dialogsSuppressed else { return }
        _ = await wait(for: BrowserPageDialog(kind: .alert, message: message), from: Self.host(of: frame))
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard !dialogsSuppressed else { return false }
        return await wait(for: BrowserPageDialog(kind: .confirm, message: message), from: Self.host(of: frame)).accept
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        guard !dialogsSuppressed else { return nil }
        let answer = await wait(for: BrowserPageDialog(kind: .prompt, message: prompt, defaultText: defaultText),
                                from: Self.host(of: frame))
        return answer.accept ? answer.text ?? defaultText ?? "" : nil
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let dialog = BrowserPageDialog(kind: .files, multiple: parameters.allowsMultipleSelection,
                                       directories: parameters.allowsDirectories)
        let answer = await wait(for: dialog, from: Self.host(of: frame))
        guard answer.accept, let files = answer.files, !files.isEmpty else { return nil }
        return parameters.allowsMultipleSelection ? files : Array(files.prefix(1))
    }

    /// Holds a page's dialog until the person or the agent answers it. The
    /// page waits, and only the page; its sheet shows while the page is in a
    /// window on screen. WebKit asks one at a time for a page.
    private func wait(for dialog: BrowserPageDialog, from host: String) async -> PageDialogAnswer {
        let answer = await withCheckedContinuation { continuation in
            waiting = WaitingAnswer(.dialog(dialog, host: host)) { continuation.resume(returning: $0) }
            emit(.dialogChanged(dialog))
            showWaitingSheet()
        }
        if answer.suppress { dialogsSuppressed = true }
        return answer
    }

    /// Whether the person allows a download they didn't ask for. It waits
    /// for their answer as a page dialog does; only the person answers it.
    /// A page whose downloads they stopped gets none. A newer download
    /// takes the place of one waiting, in the same sheet, as WebKit keeps
    /// only a frame's latest navigation; the sheet is never replaced, so a
    /// page starting downloads over and over can't keep it from being used.
    private func allowsDownload(_ request: BrowserDownloadRequest) async -> Bool {
        guard !downloadsSuppressed else { return false }
        let page = generation
        let answer = await withCheckedContinuation { continuation in
            let resume: (PageDialogAnswer) -> Void = { continuation.resume(returning: $0) }
            if let waitingDownload {
                waitingDownload.replace(.download(request), resume: resume)
                waitingDownload.sheet?.update(request)
                emit(.downloadWaiting(request))
                return
            }
            waitingDownload = WaitingAnswer(.download(request), resume: resume)
            emit(.downloadWaiting(request))
            showWaitingSheet()
        }
        // The page may have gone between the answer and now.
        guard generation == page else { return false }
        if answer.suppress { downloadsSuppressed = true }
        return answer.accept
    }

    /// Shows a waiting sheet, the page dialog's first, once the page is in
    /// a window on screen, and takes it down, still waiting, when the page
    /// leaves it. One shows at a time.
    fileprivate func showWaitingSheet() {
        let questions = [waiting, waitingDownload].compactMap { $0 }
        guard let window = webView.window, window.isVisible else {
            for question in questions {
                question.sheet?.withdraw()
                question.sheet = nil
            }
            return
        }
        guard questions.allSatisfy({ $0.sheet == nil }), let next = questions.first else { return }
        // Another sheet, or one on its way out, holds the window; show this
        // one once it ends.
        guard window.attachedSheet == nil else { showAfterSheetEnds(on: window); return }
        let done: @MainActor (PageDialogAnswer) -> Void = { [weak self] answer in self?.finish(next, answer) }
        switch next.question {
        case .dialog(let dialog, let host): next.sheet = BrowserDialogs.present(dialog, from: host, in: window, completion: done)
        case .download(let request): next.sheet = BrowserDialogs.present(request, in: window, completion: done)
        }
    }

    private func showAfterSheetEnds(on window: NSWindow) {
        // The page may have moved windows since it last waited.
        if let sheetEndObserver { NotificationCenter.default.removeObserver(sheetEndObserver) }
        sheetEndObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let observer = self.sheetEndObserver { NotificationCenter.default.removeObserver(observer) }
                self.sheetEndObserver = nil
                // The ended sheet leaves the window after this turn.
                Task { @MainActor [weak self] in self?.showWaitingSheet() }
            }
        }
    }

    private func finish(_ question: WaitingAnswer, _ answer: PageDialogAnswer) {
        if waiting === question {
            waiting = nil
            question.sheet?.withdraw()
            emit(.dialogChanged(nil))
        } else if waitingDownload === question {
            waitingDownload = nil
            question.sheet?.withdraw()
            emit(.downloadWaiting(nil))
        } else {
            return
        }
        question.resume(answer)
        // The other question's sheet follows once this one is down.
        Task { @MainActor [weak self] in self?.showWaitingSheet() }
    }

    func answerPageDialog(accept: Bool, text: String?) -> Bool {
        guard let waiting, let dialog = pageDialog else { return false }
        finish(waiting, PageDialogAnswer(accept: dialog.kind == .alert || (accept && dialog.kind != .files), text: text))
        return true
    }

    func choosePageFiles(_ files: [URL]) -> Bool {
        guard let waiting, pageDialog?.kind == .files else { return false }
        finish(waiting, PageDialogAnswer(accept: true, files: files))
        return true
    }

    /// Answers the waiting download as its sheet's buttons would. Returns
    /// false when none is waiting. Not part of the agent's engine: only the
    /// person allows a download.
    func answerDownload(allow: Bool, suppress: Bool = false) -> Bool {
        guard let waitingDownload else { return false }
        finish(waitingDownload, PageDialogAnswer(accept: allow, suppress: suppress))
        return true
    }

    private static func host(of frame: WKFrameInfo) -> String {
        let origin = frame.securityOrigin
        guard !origin.host.isEmpty else { return "" }
        let standard = (origin.protocol == "https" && origin.port == 443) || (origin.protocol == "http" && origin.port == 80)
        return origin.port == 0 || standard ? origin.host : "\(origin.host):\(origin.port)"
    }
}

// MARK: Agent

extension WebKitBrowserEngine {
    /// Agent page scripts run here, apart from the page's own scripts.
    private static let agentWorld = WKContentWorld.world(name: "kit.browser-agent")
    private static let agentLibrary: String = Bundle.module.url(forResource: "BrowserAgent", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    func runAgentScript(_ operation: String, arguments: [String: Any]) async throws -> String {
        guard !Self.agentLibrary.isEmpty else { throw BrowserAgentError("The browser agent script is missing from this build.") }
        let body = Self.agentLibrary + "\nreturn globalThis.__kitAgent.run(op, args);"
        let result = try await webView.callAsyncJavaScript(body, arguments: ["op": operation, "args": arguments],
                                                           in: nil, contentWorld: Self.agentWorld)
        guard let text = result as? String else { throw BrowserAgentError("The page returned no result.") }
        return text
    }

    func sendInput(_ input: BrowserInput) throws {
        guard let window = webView.window else { throw BrowserAgentError("The page isn’t in a window.") }
        try webView.deliverAgentInput { try deliver(input, in: window) }
    }

    private func deliver(_ input: BrowserInput, in window: NSWindow) throws {
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, clicks: Int) throws -> NSEvent {
            inputEvents += 1
            guard let event = NSEvent.mouseEvent(with: type, location: webView.convert(point, to: nil), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: inputEvents, clickCount: clicks,
                                                 pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1) else {
                throw BrowserAgentError("The input couldn’t be made.")
            }
            return event
        }
        switch input {
        case .move(let point): webView.mouseMoved(with: try mouse(.mouseMoved, point, clicks: 0))
        case .down(let point, let clicks): webView.mouseDown(with: try mouse(.leftMouseDown, point, clicks: clicks))
        case .dragged(let point): webView.mouseDragged(with: try mouse(.leftMouseDragged, point, clicks: 1))
        case .up(let point, let clicks): webView.mouseUp(with: try mouse(.leftMouseUp, point, clicks: clicks))
        case .keys(let keys):
            // Keys type only into the first responder. Borrow it and give it
            // back in this same step, so no keystroke of the person's lands
            // in the page.
            let previous = window.firstResponder
            if previous !== webView { window.makeFirstResponder(webView) }
            defer { if previous !== webView { window.makeFirstResponder(previous) } }
            for key in keys {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key.modifiers,
                                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                       context: nil, characters: key.characters,
                                                       charactersIgnoringModifiers: key.characters.lowercased(),
                                                       isARepeat: false, keyCode: key.keyCode) else {
                        throw BrowserAgentError("The key couldn’t be made.")
                    }
                    if type == .keyDown { webView.keyDown(with: event) } else { webView.keyUp(with: event) }
                }
            }
        }
    }

    /// Annotation page scripts run here, apart from the page's scripts
    /// and the agent's.
    private static let annotationWorld = WKContentWorld.world(name: "kit.browser-annotate")
    private static let annotationLibrary: String = Bundle.module.url(forResource: "BrowserAnnotate", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    func runAnnotationScript(_ operation: String, arguments: [String: Any]) async throws -> String {
        guard !Self.annotationLibrary.isEmpty else { throw BrowserAgentError("The annotation script is missing from this build.") }
        let body = Self.annotationLibrary + "\nreturn globalThis.__kitAnnotate.run(op, args);"
        let result = try await webView.callAsyncJavaScript(body, arguments: ["op": operation, "args": arguments],
                                                           in: nil, contentWorld: Self.annotationWorld)
        guard let text = result as? String else { throw BrowserAgentError("The page returned no result.") }
        return text
    }

    func pageImage(of rect: CGRect) async throws -> CGImage {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = rect
        configuration.afterScreenUpdates = false
        let image = try await webView.takeSnapshot(configuration: configuration)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw BrowserAgentError("The page couldn’t be captured.")
        }
        return cgImage
    }

    func viewportImage() async throws -> CGImage {
        let image = try await webView.takeSnapshot(configuration: nil)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw BrowserAgentError("The page couldn’t be captured.")
        }
        return cgImage
    }
}

// MARK: Downloads

extension WebKitBrowserEngine: WKDownloadDelegate {
    private func adopt(_ download: WKDownload, source: URL?) {
        download.delegate = self
        if let source { downloadSources[ObjectIdentifier(download)] = source }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        let reserved = Set(Self.activeDownloads)
        let file = BrowserDownloads.destination(for: suggestedFilename, in: downloadFolder) {
            reserved.contains($0) || FileManager.default.fileExists(atPath: $0.path)
        }
        downloadFiles[ObjectIdentifier(download)] = file
        Self.activeDownloads.append(file)
        return file
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        let source = downloadSources.removeValue(forKey: key) ?? download.originalRequest?.url
        guard let file = downloadFiles.removeValue(forKey: key) else { return }
        Self.release(file)
        BrowserDownloads.quarantine(file, source: source)
        emit(.downloadFinished(file: file, source: source))
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        downloadSources[key] = nil
        let file = downloadFiles.removeValue(forKey: key)
        if let file { Self.release(file) }
        let name = file?.lastPathComponent ?? download.originalRequest?.url?.lastPathComponent ?? "download"
        emit(.downloadFailed(filename: name, message: error.localizedDescription))
    }
}

extension WebKitBrowserEngine {
    /// Destinations of downloads in progress in any tab, so two at once
    /// never pick the same name.
    fileprivate static var activeDownloads: [URL] = []

    fileprivate static func release(_ file: URL) {
        if let index = activeDownloads.firstIndex(of: file) { activeDownloads.remove(at: index) }
    }
}

/// A page dialog, file chooser, or download waiting for an answer, and its
/// sheet while one shows.
@MainActor private final class WaitingAnswer {
    enum Question {
        case dialog(BrowserPageDialog, host: String)
        case download(BrowserDownloadRequest)
    }
    private(set) var question: Question
    private(set) var resume: (PageDialogAnswer) -> Void
    var sheet: PageDialogSheet?

    init(_ question: Question, resume: @escaping (PageDialogAnswer) -> Void) {
        self.question = question
        self.resume = resume
    }

    /// Asks `question` in this one's place, declining this one.
    func replace(_ question: Question, resume: @escaping (PageDialogAnswer) -> Void) {
        let declined = self.resume
        self.question = question
        self.resume = resume
        declined(PageDialogAnswer(accept: false))
    }
}

/// The page's view, noting when the person last clicked or typed in it.
private final class KitWebView: WKWebView {
    /// Told when the page enters or leaves a window.
    var windowChanged: (() -> Void)?
    /// Told when the person clicks a local page's link to a file outside
    /// its folder: the file, whether it opens in a new tab, and whether
    /// that tab comes to the front.
    var fileLinkActivated: ((URL, Bool, Bool) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowChanged?()
    }

    private var lastInteraction: Date?

    /// How long after a click or key press the page may start a download,
    /// like the web's transient user activation.
    static let activationWindow: TimeInterval = 5

    var recentlyInteracted: Bool {
        lastInteraction.map { Date().timeIntervalSince($0) < Self.activationWindow } ?? false
    }

    func interacted() {
        guard !agentInput else { return }
        lastInteraction = Date()
        linkGesture = lastInteraction
    }

    /// The person's latest click or key press, until a link it activated
    /// opens a new tab, so each opens one at most.
    private var linkGesture: Date?

    /// Ends the person's latest use of the page for opening links, as when
    /// the page leaves.
    func endLinkGesture() { linkGesture = nil }

    /// Whether the person just clicked or pressed a key in the page,
    /// ending it, so a link they asked to open in a new tab may open one.
    func takeLinkGesture() -> Bool {
        defer { linkGesture = nil }
        return linkGesture.map { Date().timeIntervalSince($0) < Self.activationWindow } ?? false
    }

    /// Gives a window the page opened the person's recent click or key
    /// press that opened it.
    func carryActivation(from opener: KitWebView) {
        if opener.recentlyInteracted { lastInteraction = opener.lastInteraction }
    }

    /// Whether the agent's input is being delivered. The agent's input
    /// isn't the person's: it gives the page no activation for downloads or
    /// links to other apps, and ends any the person gave.
    private var agentInput = false

    func deliverAgentInput(_ deliver: () throws -> Void) rethrows {
        lastInteraction = nil
        linkGesture = nil
        agentInput = true
        defer { agentInput = false }
        try deliver()
    }

    override func mouseDown(with event: NSEvent) { interacted(); super.mouseDown(with: event) }
    override func rightMouseDown(with event: NSEvent) { interacted(); super.rightMouseDown(with: event) }
    override func keyDown(with event: NSEvent) { interacted(); super.keyDown(with: event) }

    /// Told when the person clicks a mouse's back or forward button.
    var historyButtonClicked: ((BrowserHistoryStep) -> Void)?
    /// The back or forward button pressed over the page, until released.
    private var pressedHistoryButton: Int?

    /// A mouse's back and forward buttons reach the page, as in Chrome,
    /// and then step through the tab's history when released.
    /// Like Kit's own Back and Forward, they aren't the person using the
    /// page, so they give it no activation, which would outlast the page
    /// it leaves.
    override func otherMouseDown(with event: NSEvent) {
        if BrowserHistoryStep(mouseButton: event.buttonNumber) != nil {
            pressedHistoryButton = event.buttonNumber
        } else {
            interacted()
        }
        super.otherMouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        super.otherMouseUp(with: event)
        guard pressedHistoryButton == event.buttonNumber,
              let step = BrowserHistoryStep(mouseButton: event.buttonNumber) else { return }
        pressedHistoryButton = nil
        historyButtonClicked?(step)
    }

    // MARK: Link menu

    /// WebKit's link menu item that opens the link in a new window.
    static let openLinkInNewWindow = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierOpenLinkInNewWindow")
    /// Passes on the menu's Open Link in New Tab, noting it was chosen.
    private var menuForwarder: MenuForwarder?
    /// When the person chose Open Link in New Tab, until the window it
    /// asks for is opened.
    private var backgroundLinkRequest: Date?

    /// A page's windows open as tabs, so the link menu's Open Link in New
    /// Window is Open Link in New Tab. WebKit still opens the link; Kit
    /// notes the choice so its tab opens behind.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        menuForwarder = nil
        guard let item = menu.items.first(where: { $0.identifier == Self.openLinkInNewWindow }) else { return }
        item.title = "Open Link in New Tab"
        let forwarder = MenuForwarder(target: item.target, action: item.action) { [weak self] in
            self?.backgroundLinkRequest = Date()
        }
        item.target = forwarder
        item.action = #selector(MenuForwarder.forward(_:))
        menuForwarder = forwarder
    }

    /// Whether the person just chose Open Link in New Tab, ending it.
    func takeBackgroundLinkRequest() -> Bool {
        defer { backgroundLinkRequest = nil }
        return backgroundLinkRequest.map { Date().timeIntervalSince($0) < 2 } ?? false
    }
}

/// Sends a menu item's action on to the target it had, after telling Kit.
@MainActor private final class MenuForwarder: NSObject {
    private weak var target: AnyObject?
    private let action: Selector?
    private let chosen: () -> Void

    init(target: AnyObject?, action: Selector?, chosen: @escaping () -> Void) {
        self.target = target
        self.action = action
        self.chosen = chosen
    }

    @objc func forward(_ sender: NSMenuItem) {
        chosen()
        guard let action else { return }
        NSApp.sendAction(action, to: target, from: sender)
    }
}
