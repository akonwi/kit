import AuthenticationServices
import KitConversationUI
import Observation
import UIKit

/// The page a sign-in happens on, shown over Kit.
@MainActor
protocol AuthorizationBrowser: AnyObject {
    /// Shows `url`. `ended` runs once when the page closes, however that
    /// happens, and says whether it could be shown at all.
    func open(_ url: URL, ended: @escaping (_ shown: Bool) -> Void)
    func close()
}

/// The system's sign-in sheet, which shares Safari's sign-ins after asking.
@MainActor
final class SystemAuthorizationBrowser: NSObject, AuthorizationBrowser, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    /// The window the page opened over.
    private var window: UIWindow?

    func open(_ url: URL, ended: @escaping (Bool) -> Void) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        window = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.keyWindow
        guard window != nil else { return ended(false) }
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme(AuthorizationCallbackListener.returnScheme)) { [weak self] _, error in
            let shown = error.map { ($0 as? ASWebAuthenticationSessionError)?.code == .canceledLogin } ?? true
            Task { @MainActor in
                self?.session = nil
                ended(shown)
            }
        }
        session.presentationContextProvider = self
        self.session = session
        if !session.start() {
            self.session = nil
            ended(false)
        }
    }

    func close() { session?.cancel() }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window! }
}

/// Signs in to an MCP server for one request at a time: opens its
/// authorization page, catches the redirect, and hands it over once.
/// Closing the page only ends the attempt.
@MainActor @Observable
final class AuthorizationSignIn {
    /// The request being signed in to, while its page is open.
    private(set) var flow: InteractionFlow?
    @ObservationIgnored private let makeBrowser: () -> any AuthorizationBrowser
    @ObservationIgnored private var browser: (any AuthorizationBrowser)?
    @ObservationIgnored private var listener: AuthorizationCallbackListener?
    @ObservationIgnored private var returning: Task<Void, Never>?

    init(browser: @escaping () -> any AuthorizationBrowser = { SystemAuthorizationBrowser() }) {
        makeBrowser = browser
    }

    isolated deinit { stop() }

    /// Opens the request's page. `received` gets its redirect, at most once.
    func start(_ flow: InteractionFlow, received: @escaping (URL) -> Void) {
        guard self.flow == nil, let page = flow.authorizationURL, let redirect = flow.authorizationRedirect else { return }
        self.flow = flow
        flow.error = nil
        let listener = AuthorizationCallbackListener(redirect: redirect) { [weak self] event in
            guard let self, self.flow === flow else { return }
            switch event {
            case .ready: self.show(page, for: flow)
            case .failed: self.fail(flow, "Another app is using the address this sign-in returns to. Close it, then try again.")
            case .received(let url):
                self.finish()
                let refused = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "error" } == true
                if refused { flow.error = "The sign-in wasn’t approved." } else { received(url) }
            }
        }
        self.listener = listener
        returning = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIApplication.willEnterForegroundNotification).map({ _ in }) {
                guard let self, self.listener === listener else { return }
                listener.resume()
            }
        }
        listener.start()
    }

    /// Closes the page of a request that no longer waits.
    func stop() {
        guard flow != nil else { return }
        let browser = browser
        finish()
        browser?.close()
    }

    private func show(_ page: URL, for flow: InteractionFlow) {
        let browser = makeBrowser()
        self.browser = browser
        browser.open(page) { [weak self, weak browser] shown in
            guard let self, let browser, self.browser === browser else { return }
            if shown { self.finish() } else { self.fail(flow, "Kit couldn’t open the sign-in page.") }
        }
    }

    private func fail(_ flow: InteractionFlow, _ reason: String) {
        stop()
        flow.error = reason
    }

    /// Ends the attempt. A received redirect sends the page to a scheme that
    /// closes it, so it's closed here only if it's still up a moment later.
    private func finish() {
        listener?.stop()
        listener = nil
        returning?.cancel()
        returning = nil
        if let browser {
            Task {
                try? await Task.sleep(for: .seconds(2))
                browser.close()
            }
        }
        browser = nil
        flow = nil
    }
}
