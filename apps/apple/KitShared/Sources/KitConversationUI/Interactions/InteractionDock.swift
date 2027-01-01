import SwiftUI

/// A pending request above the composer until it is answered or
/// cancelled: what's being asked, its detail and answer, then buttons. On the
/// Mac it follows the TUI's dock, keys included; on iOS it's a card with
/// full-width buttons that folds away to read the transcript.
///
/// The app supplies how a detail's Markdown draws and the field a typed answer
/// goes in, which may dictate. The dock calls `send` once the flow has its
/// answer and `cancel` to decline the request.
public struct InteractionDock<Detail: View, Field: View>: View {
    let flow: InteractionFlow
    let pendingCount: Int
    let enabled: Bool
    let answerBusy: Bool
    let takesFocus: Bool
    let focusRequest: UUID?
    let returnFocus: (() -> Void)?
    let maxHeight: CGFloat
    let redirectHint: String?
    let send: () -> Void
    let cancel: () -> Void
    let cancelFromKeyboard: () -> Void
    let collapse: (() -> Void)?
    let signingIn: Bool
    let signIn: (() -> Void)?
    let detail: (String) -> Detail
    let field: (InteractionAnswerField) -> Field

    /// - Parameters:
    ///   - flow: The request's questions and answers.
    ///   - pendingCount: How many requests are waiting, this one included.
    ///   - enabled: Whether the request can be answered now, such as while
    ///     the app is connected.
    ///   - answerBusy: Whether the answer field is still filling in the
    ///     answer, such as with dictated words; Submit waits for it.
    ///   - takesFocus: On the Mac, whether the dock takes keyboard focus when
    ///     it appears. It waits while another part of the window is focused.
    ///   - focusRequest: On the Mac, changes when the composer hands focus to the dock.
    ///   - returnFocus: On the Mac, takes focus back to the composer.
    ///   - maxHeight: On the Mac, the tallest the dock may grow; past it the
    ///     body scrolls.
    ///   - redirectHint: What to do with an authorization's page when the
    ///     app's own browser receives its redirect. Without it, the dock asks
    ///     for the address the browser ends up at.
    ///   - send: Sends the flow's answers.
    ///   - cancel: Declines the request.
    ///   - cancelFromKeyboard: Handles Escape when it should interrupt answer entry first.
    ///   - collapse: On iOS, folds the dock away to read the transcript.
    ///   - signingIn: On iOS, whether the authorization's page is open.
    ///   - signIn: On iOS, opens the authorization's page and answers with the
    ///     redirect it ends at. Without it, or for a page whose redirect
    ///     can't be received, the dock asks for the address.
    ///   - detail: A request's or question's detail, as Markdown.
    ///   - field: The field a typed answer goes in.
    public init(flow: InteractionFlow, pendingCount: Int, enabled: Bool = true, answerBusy: Bool = false,
                takesFocus: Bool = true, maxHeight: CGFloat = .infinity, redirectHint: String? = nil,
                focusRequest: UUID? = nil, returnFocus: (() -> Void)? = nil,
                send: @escaping () -> Void, cancel: @escaping () -> Void, cancelFromKeyboard: (() -> Void)? = nil, collapse: (() -> Void)? = nil,
                signingIn: Bool = false, signIn: (() -> Void)? = nil,
                @ViewBuilder detail: @escaping (String) -> Detail,
                @ViewBuilder field: @escaping (InteractionAnswerField) -> Field) {
        self.flow = flow
        self.pendingCount = pendingCount
        self.enabled = enabled
        self.answerBusy = answerBusy
        self.takesFocus = takesFocus
        self.focusRequest = focusRequest
        self.returnFocus = returnFocus
        self.maxHeight = maxHeight
        self.redirectHint = redirectHint
        self.send = send
        self.cancel = cancel
        self.cancelFromKeyboard = cancelFromKeyboard ?? cancel
        self.collapse = collapse
        self.signingIn = signingIn
        self.signIn = flow.authorizationRedirect == nil ? nil : signIn
        self.detail = detail
        self.field = field
    }

    public var body: some View {
        #if os(macOS)
        DeskInteractionDock(dock: self)
        #else
        PhoneInteractionDock(dock: self)
        #endif
    }

    /// Runs an answer step, and sends the request once it is answered.
    func forward(_ step: () -> Bool) {
        guard enabled, !flow.submitting else { return }
        if step() { send() }
    }

    /// What a typed answer's field says before anything is typed.
    var placeholder: String {
        if flow.guided { return "Type an answer" }
        #if os(macOS)
        if flow.authorizationURL != nil { return "Paste the address your browser ended up at" }
        #else
        if flow.authorizationURL != nil { return "Paste the address" }
        #endif
        return flow.placeholder ?? "Type a response"
    }

    /// What the dock says under an authorization's page.
    var authorizationHint: String {
        if flow.authorizationRedirect != nil, let redirectHint { return redirectHint }
        return "Approve access in your browser, then paste the address it ends up at."
    }

    /// The field for the current question's typed answer.
    func answerField(submit: @escaping () -> Void, back: @escaping () -> Void,
                     focusRequest: UUID? = nil) -> Field {
        // The question it was made for, so a page sliding out keeps its text.
        let flow = flow, step = flow.step
        return field(InteractionAnswerField(
            flow: flow,
            text: Binding(get: { flow.answers[step].text }, set: { flow.answers[step].text = $0 }),
            prompt: placeholder, pastesAddress: flow.authorizationURL != nil,
            enabled: enabled && !flow.submitting, autofocus: takesFocus,
            submit: submit, back: back, cancel: cancel, focusRequest: focusRequest,
            returnFocus: returnFocus))
    }
}

/// What a typed answer's field needs from the dock. The app draws the field,
/// with dictation if it offers it.
public struct InteractionAnswerField {
    /// The request being answered.
    public let flow: InteractionFlow
    /// The current question's answer.
    public let text: Binding<String>
    /// What the field says before anything is typed.
    public let prompt: String
    /// Whether the answer is an address pasted from a browser, which is
    /// neither dictated nor autocorrected.
    public let pastesAddress: Bool
    /// Whether the answer can be changed and sent now.
    public let enabled: Bool
    /// On the Mac, whether the field takes keyboard focus when it appears.
    public let autofocus: Bool
    /// Return: answers with the text, or skips an optional question.
    public let submit: () -> Void
    /// Page Up: back to the previous question.
    public let back: () -> Void
    /// Escape: declines the request.
    public let cancel: () -> Void
    /// Explicit Mac keyboard focus, separate from mount-time autofocus.
    public let focusRequest: UUID?
    public let returnFocus: (() -> Void)?
}
