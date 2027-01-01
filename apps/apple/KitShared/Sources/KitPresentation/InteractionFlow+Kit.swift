import Foundation
import KitClient
import KitConversationUI

extension InteractionFlow {
    /// Builds the flow for a Kit interaction request. A request this client
    /// can't present still gets a flow, so it can be cancelled rather than
    /// left waiting.
    public convenience init(request: WireInteractionRequest) throws {
        guard request.id.hasPrefix("interaction_") else { throw ClientError.invalidPayload }
        do {
            try self.init(supported: request)
        } catch {
            self.init(title: request.title.isEmpty ? "Request" : request.title, guided: false,
                      unsupported: "This version of Kit can’t answer this request. Update Kit, or cancel it.",
                      requestID: request.id, source: request.plugin?.pluginId, detail: request.detail,
                      placeholder: request.placeholder, offersChoice: Self.offersChoice(request, guided: false),
                      acceptsEmptyAnswer: request.plugin != nil, authorizationURL: Self.authorizationURL(request),
                      redirectURI: request.redirectUri, questions: [.init(prompt: request.title)])
        }
    }

    private convenience init(supported request: WireInteractionRequest) throws {
        guard !request.title.isEmpty, (request.questions?.count ?? 0) <= 32 else { throw ClientError.invalidPayload }
        typealias Choices = (ids: [String], labels: [String: String], details: [String: String])
        func choices(_ options: [WireInteractionOption]) throws -> Choices {
            guard options.count <= 64, Set(options.map(\.id)).count == options.count,
                  options.allSatisfy({ !$0.id.isEmpty && !$0.label.isEmpty }) else { throw ClientError.invalidPayload }
            return (options.map(\.id), Dictionary(uniqueKeysWithValues: options.map { ($0.id, $0.label) }),
                    Dictionary(uniqueKeysWithValues: options.compactMap { option in option.detail.map { (option.id, $0) } }))
        }
        var questions: [Question] = []
        switch request.kind.rawValue {
        case "confirm":
            let plugin = request.plugin != nil
            let yes = request.confirmLabel.flatMap { $0.isEmpty ? nil : $0 } ?? (plugin ? "Confirm" : "Yes")
            let no = request.cancelLabel.flatMap { $0.isEmpty ? nil : $0 } ?? (plugin ? "Cancel" : "No")
            questions = [.init(prompt: request.title, detail: request.detail ?? "", kind: .boolean,
                options: ["true", "false"], optionLabels: ["true": yes, "false": no])]
        case "input": questions = [.init(prompt: request.title, detail: request.detail ?? "")]
        case "authorize":
            guard let page = Self.authorizationURL(request),
                  AuthorizationRedirect(authorization: page, redirectURI: request.redirectUri) != nil else { throw ClientError.invalidPayload }
            questions = [.init(prompt: request.title, detail: request.detail ?? "")]
        case "select":
            let choices = try choices(request.options ?? [])
            guard !choices.ids.isEmpty else { throw ClientError.invalidPayload }
            questions = [.init(prompt: request.title, detail: request.detail ?? "", kind: .select,
                options: choices.ids, optionLabels: choices.labels, optionDetails: choices.details)]
        case "guided":
            for question in request.questions ?? [] {
                let kind: Kind
                switch question.kind.rawValue {
                case "text": kind = .text
                case "select": kind = .select
                case "multiselect": kind = .multiselect
                case "boolean": kind = .boolean
                default: throw ClientError.invalidPayload
                }
                let choices = try choices(question.options ?? [])
                if kind == .select || kind == .multiselect { guard !choices.ids.isEmpty else { throw ClientError.invalidPayload } }
                questions.append(.init(id: question.id, prompt: question.prompt, detail: question.detail ?? "", kind: kind,
                    required: question.required, options: kind == .boolean ? ["true", "false"] : choices.ids,
                    optionLabels: kind == .boolean ? ["true": "Yes", "false": "No"] : choices.labels,
                    optionDetails: kind == .boolean ? [:] : choices.details))
            }
        default: throw ClientError.invalidPayload
        }
        guard !questions.isEmpty else { throw ClientError.invalidPayload }
        let guided = request.kind.rawValue == "guided"
        self.init(title: request.title, confirmation: request.kind.rawValue == "confirm", guided: guided,
                  requestID: request.id, source: request.plugin?.pluginId, detail: request.detail,
                  placeholder: request.placeholder, offersChoice: Self.offersChoice(request, guided: guided),
                  acceptsEmptyAnswer: request.plugin != nil, authorizationURL: Self.authorizationURL(request),
                  redirectURI: request.redirectUri, questions: questions)
        if request.kind.rawValue == "input" { answers[0].text = request.initialValue ?? "" }
        confirming = request.defaultValue == true
    }

    /// Plugin confirmations, and any with a default, highlight one answer
    /// that Return chooses and Tab switches.
    private static func offersChoice(_ request: WireInteractionRequest, guided: Bool) -> Bool {
        !guided && (request.plugin != nil || request.defaultValue != nil)
    }

    /// The https page an authorize request asks the user to open.
    private static func authorizationURL(_ request: WireInteractionRequest) -> URL? {
        guard request.kind.rawValue == "authorize", let raw = request.url, let url = URL(string: raw),
              url.scheme?.lowercased() == "https", url.host() != nil else { return nil }
        return url
    }

    /// The answer to send for the request this flow was built from, or the
    /// cancellation. Nil for a flow not built from a request, or an answer
    /// to a request this client can't present.
    public func response(cancelled: Bool) -> WireInteractionResponse? {
        guard let requestID, cancelled || unsupported == nil else { return nil }
        var confirmed: Bool?, value: String?, selected: String?, guided: [String: WireInteractionAnswer]?
        if !cancelled {
            if self.guided {
                guided = [:]
                for (question, answer) in zip(questions, answers) {
                    guard let id = question.id else { return nil }
                    guided?[id] = WireInteractionAnswer(
                        text: !answer.skipped && question.kind == .text ? answer.text : nil,
                        boolean: !answer.skipped && question.kind == .boolean ? answer.choices.contains("true") : nil,
                        optionIds: !answer.skipped && (question.kind == .select || question.kind == .multiselect)
                            ? question.options.filter(answer.choices.contains) : nil,
                        skipped: answer.skipped ? true : nil)
                }
            } else {
                switch questions[0].kind {
                case .boolean: confirmed = answers[0].choices.contains("true")
                case .text: value = answers[0].text
                case .select: selected = questions[0].options.first(where: answers[0].choices.contains)
                case .multiselect: return nil
                }
            }
        }
        return .init(requestId: requestID, cancelled: cancelled ? true : nil, confirmed: confirmed,
            value: value, selectedOptionId: selected, answers: guided)
    }
}
