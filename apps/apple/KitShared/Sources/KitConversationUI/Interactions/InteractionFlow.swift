import Foundation
import Observation

/// One pending request's answers and highlight, as the interaction dock
/// presents it. Keys and clicks follow the TUI's dock: a single choice answers
/// at once, a multiple choice toggles, y and n answer a confirmation, and a
/// guided request is sent only after its last question.
///
/// It knows nothing of where a request came from: an app builds one from its
/// own request and sends the answers back in its own form.
@MainActor @Observable
public final class InteractionFlow: Identifiable {
    public enum Kind: Sendable { case text, select, multiselect, boolean }
    /// How the current question is answered.
    public enum Mode: Equatable, Sendable { case confirm, text, choice, multiple, authorize, unsupported }
    public struct Question {
        /// The app's identifier for the question, to match its answer back.
        public var id: String?
        public let prompt: String
        public var detail = ""
        public var kind: Kind = .text
        public var required = true
        public var options: [String] = []
        public var optionLabels: [String: String] = [:]
        public var optionDetails: [String: String] = [:]

        public init(id: String? = nil, prompt: String, detail: String = "", kind: Kind = .text, required: Bool = true,
                    options: [String] = [], optionLabels: [String: String] = [:], optionDetails: [String: String] = [:]) {
            self.id = id
            self.prompt = prompt
            self.detail = detail
            self.kind = kind
            self.required = required
            self.options = options
            self.optionLabels = optionLabels
            self.optionDetails = optionDetails
        }
    }
    public struct Answer {
        public var text = ""
        public var choices: Set<String> = []
        public var skipped = false

        public init(text: String = "", choices: Set<String> = [], skipped: Bool = false) {
            self.text = text
            self.choices = choices
            self.skipped = skipped
        }
    }
    /// The app's identifier for the request, so a refreshed list of pending
    /// requests keeps this flow and its answers.
    public let requestID: String?
    /// Who is asking, shown beside the title, such as a plugin.
    public let source: String?
    /// The text field's placeholder, when the request has its own.
    public let placeholder: String?
    /// Whether Return chooses a highlighted answer of a confirmation, which
    /// Tab switches.
    public let offersChoice: Bool
    /// Whether an empty text answer is sent rather than skipping the question.
    public let acceptsEmptyAnswer: Bool
    /// The https page an authorization asks the user to approve access on.
    /// The redirect it ends at is the answer.
    public let authorizationURL: URL?
    /// Where the authorization page sends the browser once access is approved.
    public let authorizationRedirect: AuthorizationRedirect?
    private let requestDetail: String?
    public var submitting = false
    public var error: String?
    public let id = UUID()
    public let title: String
    public let confirmation: Bool
    /// Questions answered one at a time and sent together.
    public let guided: Bool
    /// Why this client can't answer the request; it can only be cancelled.
    public let unsupported: String?
    public let questions: [Question]
    public var answers: [Answer]
    public private(set) var step = 0
    /// The highlighted option of the current question.
    public var cursor = 0
    /// The highlighted answer of a confirmation that offers a choice.
    public var confirming = false
    public var question: Question { questions[step] }

    public var mode: Mode {
        if unsupported != nil { return .unsupported }
        if authorizationRedirect != nil { return .authorize }
        switch question.kind {
        case .text: return .text
        case .select: return .choice
        case .multiselect: return .multiple
        case .boolean: return .confirm
        }
    }
    /// Answers an authorization with the redirect the browser received.
    public func receiveRedirect(_ url: URL) -> Bool {
        guard !submitting, authorizationRedirect?.matches(url) == true else { return false }
        answers[step].text = url.absoluteString
        return advance()
    }
    /// Whether an authorization's redirect was received and still has to
    /// reach the server.
    public var holdsRedirect: Bool { mode == .authorize && !submitting && !answers[step].text.isEmpty }
    /// The request's own detail, shown above a guided question.
    public var detail: String { requestDetail ?? (guided ? "" : question.detail) }
    public var isLastStep: Bool { step == questions.count - 1 }
    /// Whether a question has a recorded answer, for the step trail.
    public func answered(_ index: Int) -> Bool {
        let answer = answers[index]
        return !answer.skipped && (!answer.text.isEmpty || !answer.choices.isEmpty)
    }

    /// A flow for `questions`. An `authorizationURL` is used only when it is
    /// an https page whose state comes back to the loopback `redirectURI`.
    public init(title: String, confirmation: Bool = false, guided: Bool? = nil, unsupported: String? = nil,
                requestID: String? = nil, source: String? = nil, detail: String? = nil, placeholder: String? = nil,
                offersChoice: Bool = false, acceptsEmptyAnswer: Bool = false,
                authorizationURL: URL? = nil, redirectURI: String? = nil, questions: [Question]) {
        precondition(!questions.isEmpty)
        let redirect = authorizationURL.flatMap { url in
            url.scheme?.lowercased() == "https" && url.host() != nil
                ? AuthorizationRedirect(authorization: url, redirectURI: redirectURI) : nil
        }
        self.requestID = requestID
        self.source = source
        self.requestDetail = detail
        self.placeholder = placeholder.flatMap { $0.isEmpty ? nil : $0 }
        self.offersChoice = offersChoice
        self.acceptsEmptyAnswer = acceptsEmptyAnswer
        self.authorizationURL = redirect == nil ? nil : authorizationURL
        self.authorizationRedirect = redirect
        self.title = title
        self.confirmation = confirmation
        self.guided = guided ?? (questions.count > 1)
        self.unsupported = unsupported
        self.questions = questions
        answers = questions.map { _ in Answer() }
    }

    // MARK: Answering. Each returns true once the request is ready to send.

    /// Clicks or Return on an option: a single choice answers with it; a
    /// multiple choice toggles it.
    public func choose(_ index: Int) -> Bool {
        guard !submitting, question.options.indices.contains(index) else { return false }
        cursor = index
        let option = question.options[index]
        if mode == .multiple {
            if !answers[step].choices.insert(option).inserted { answers[step].choices.remove(option) }
            answers[step].skipped = false
            return false
        }
        answers[step] = Answer(choices: [option])
        return advance()
    }

    /// Answers a multiple choice with what is checked; nothing checked skips
    /// an optional question.
    public func continueMultiple() -> Bool {
        guard !submitting else { return false }
        if answers[step].choices.isEmpty { return skip() }
        answers[step].skipped = false
        return advance()
    }

    /// The progress indicator belongs to the answer submitted, even if the
    /// user clicked the secondary button instead of accepting the default.
    func submittingConfirmation(_ value: Bool) -> Bool {
        submitting && answers[step].choices.contains(value ? "true" : "false")
    }

    public func confirm(_ value: Bool) -> Bool {
        guard !submitting, mode == .confirm else { return false }
        answers[step] = Answer(choices: [value ? "true" : "false"])
        return advance()
    }

    /// Sends a text answer. Plugins may accept an empty answer; otherwise an
    /// empty answer skips an optional question and is ignored.
    public func submitText() -> Bool {
        guard !submitting else { return false }
        let trimmed = answers[step].text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty && !acceptsEmptyAnswer { return skip() }
        if guided { answers[step].text = trimmed }
        answers[step].skipped = false
        return advance()
    }

    public func skip() -> Bool {
        guard !submitting, guided, !question.required else { return false }
        answers[step] = Answer(skipped: true)
        return advance()
    }

    /// Tab and Next: answers the current question from its current state. A
    /// yes/no question has no state until it has been answered.
    public func next() -> Bool {
        switch mode {
        case .text: return submitText()
        case .choice: return choose(cursor)
        case .multiple: return continueMultiple()
        case .confirm: return answers[step].choices.isEmpty ? false : advance()
        case .authorize, .unsupported: return false
        }
    }

    public func back() {
        guard !submitting, step > 0 else { return }
        show(step - 1)
    }

    public func move(_ delta: Int) {
        guard !question.options.isEmpty else { return }
        cursor = min(max(0, cursor + delta), question.options.count - 1)
    }

    private func advance() -> Bool {
        if isLastStep { return true }
        show(step + 1)
        return false
    }

    /// Shows a question with its earlier answer, if any, highlighted.
    public func show(_ index: Int) {
        guard questions.indices.contains(index) else { return }
        step = index
        cursor = question.options.firstIndex { answers[index].choices.contains($0) } ?? 0
    }

    public var summary: String {
        zip(questions, answers).map { question, answer in
            let value = answer.skipped ? "Skipped" : question.kind == .text ? answer.text : question.options.filter(answer.choices.contains).map { question.optionLabels[$0] ?? $0 }.joined(separator: ", ")
            return "\(question.prompt)\n\(value)"
        }.joined(separator: "\n\n")
    }
}
