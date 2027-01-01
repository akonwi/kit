import Foundation
import KitClient
import KitConversationUI
import KitPresentation
import Observation

/// The requests a session is waiting on, as the interaction dock shows them:
/// the oldest pending one above the composer. Requests become shared
/// `InteractionFlow`s, which keep their answers across snapshots, and answers
/// go out as the Mac sends them.
@MainActor @Observable
final class SessionInteractions {
    let session: String
    private let client: any ComposerClient
    /// Pending requests, oldest first.
    private(set) var flows: [InteractionFlow] = []
    /// Keeps an answered request docked while a plugin's next one arrives.
    let hold = InteractionHold()
    /// How long an answered request stays docked after it's sent.
    private let holdWindow: Duration
    /// Whether the session's stream is live. Nothing is sent without it.
    var live = false
    /// The open sign-in page of an authorization, if any.
    private let signIn: AuthorizationSignIn
    /// A sign-in's redirect until it's sent. One received offline waits for
    /// the snapshot that says whether its request still does.
    private var redirect: (flow: InteractionFlow, url: URL)?

    init(session: String, client: any ComposerClient, holdWindow: Duration = InteractionHold.window,
         signIn: AuthorizationSignIn = AuthorizationSignIn()) {
        self.signIn = signIn
        self.session = session
        self.client = client
        self.holdWindow = holdWindow
    }

    /// The request above the composer: the oldest pending one, or the
    /// answered one still held.
    var docked: InteractionFlow? { flows.first ?? hold.flow }

    /// Only a request that reaches the front while reading Agent opens by itself.
    /// Other screens can still open it explicitly with Answer.
    var agentVisible = true

    /// A fold belongs to one request, even across screen changes.
    private var collapsedID: UUID?

    /// Whether the docked request shows as a pill instead of in full.
    var collapsed: Bool {
        get { docked != nil && docked?.id == collapsedID }
        set { collapsedID = newValue ? docked?.id : nil }
    }

    /// Takes in each snapshot, keeping the flow, and so the answers, of a
    /// request that is still pending.
    func reconcile(_ snapshot: SessionExcerpt) {
        let previous = flows
        flows = (snapshot.pendingInteractions ?? []).sorted { $0.createdAt < $1.createdAt }.compactMap { request in
            previous.first { $0.requestID == request.id } ?? (try? InteractionFlow(request: request))
        }
        // A request settled elsewhere takes its sign-in with it.
        if let flow = signIn.flow, !flows.contains(where: { $0 === flow }) { signIn.stop() }
        if let redirect, !flows.contains(where: { $0 === redirect.flow }) { self.redirect = nil }
        if !flows.isEmpty { hold.clear() }
        // The server can settle an answered request before its reply arrives.
        else if hold.flow == nil, let sent = previous.first, sent.submitting { hold.hold(sent, for: holdWindow) {} }
        if let first = flows.first, first !== previous.first { collapsed = !agentVisible }
        sendRedirect()
    }

    /// Whether the request's sign-in page is open, or its redirect waits to be sent.
    func signingIn(_ flow: InteractionFlow) -> Bool { signIn.flow === flow || redirect?.flow === flow }

    /// Opens an authorization's page. Its redirect answers the request;
    /// closing the page leaves the request waiting.
    func signIn(to flow: InteractionFlow) {
        guard live, !flow.submitting, !signingIn(flow), flows.contains(where: { $0 === flow }) else { return }
        signIn.start(flow) { [weak self] url in
            self?.redirect = (flow, url)
            self?.sendRedirect()
        }
    }

    /// Sends a received redirect, once, to the request it was for.
    private func sendRedirect() {
        guard live, let (flow, url) = redirect else { return }
        redirect = nil
        guard flows.contains(where: { $0 === flow }), flow.receiveRedirect(url) else { return }
        respond(flow, cancelled: false)
    }

    /// Runs an answer step, and sends the request once it is answered.
    func forward(_ flow: InteractionFlow, _ step: (InteractionFlow) -> Bool) {
        guard live, !flow.submitting else { return }
        if step(flow) { respond(flow, cancelled: false) }
    }

    /// Sends a request's answers.
    func send(_ flow: InteractionFlow) {
        guard live else { return }
        respond(flow, cancelled: false)
    }

    /// Cancels the request, which tells the agent it was declined.
    func cancel(_ flow: InteractionFlow) {
        guard live else { return }
        respond(flow, cancelled: true)
    }

    /// Sends an answer or cancellation. The session's stream reports what the
    /// server did with it; a failed answer stays docked with its error.
    private func respond(_ flow: InteractionFlow, cancelled: Bool) {
        guard !flow.submitting, let input = flow.response(cancelled: cancelled) else { return }
        flow.submitting = true; flow.error = nil
        let client = client, session = session
        Task {
            do {
                try await client.respond(session, input: input)
                // It stays in its sending state until something replaces it.
                // One already settled has left, or is held, and never returns.
                if flows.contains(where: { $0 === flow }) { hold.hold(flow, for: holdWindow) {} }
            } catch {
                // A redirect is good for one try; signing in again gets another.
                if flow.authorizationRedirect != nil { flow.answers[0].text = "" }
                flow.error = error.localizedDescription
                flow.submitting = false
            }
        }
    }
}
