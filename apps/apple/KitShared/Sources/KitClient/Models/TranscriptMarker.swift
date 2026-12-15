import Foundation

/// Context Kit added to a conversation that the user should see as an event
/// in the timeline rather than as a message.
public enum TranscriptMarker: Decodable, Sendable, Equatable {
    /// Earlier context was replaced by this summary.
    case compaction(summary: String)
    /// The session was forked into the session with this ID.
    case fork(sessionID: String)
    /// The user changed the session's working directory.
    case workingDirectory(path: String, previous: String?)
    /// The turn ended without completing, with the server's reason.
    case turnEnded(TurnEnd, message: String)
    /// An MCP server said these subscribed resources changed. More counts
    /// further resources the server named beyond `uris`.
    case resourcesUpdated(server: String, uris: [String], more: Int)
    /// Subagent tasks finished, or requests to subagents settled, in one
    /// delivery to the parent.
    case subagentOutcomes([SubagentOutcome])

    public enum TurnEnd: String, Decodable, Sendable, Equatable {
        case failed, stopped, interrupted
    }
}

/// A request or reply that another subagent sent to this one.
public struct SubagentInboxMessage: Decodable, Sendable, Equatable {
    public enum Kind: String, Decodable, Sendable { case request, reply }
    public let kind: Kind
    /// The other agent, when the server named it.
    public let from: String?
    /// The message, or why the request failed.
    public let text: String
    public let failed: Bool

    public init(kind: Kind, from: String?, text: String, failed: Bool) {
        self.kind = kind
        self.from = from
        self.text = text
        self.failed = failed
    }
}

/// How a subagent's task, or a request to a subagent, ended, as the parent
/// reads it.
public struct SubagentOutcome: Decodable, Sendable, Equatable {
    public enum Kind: String, Decodable, Sendable { case task, request }
    public enum Tone: String, Decodable, Sendable { case done, failed, stopped }
    public let kind: Kind
    public let agent: String
    public let state: String
    /// The task's result or the request's reply.
    public let summary: String?
    /// Why the task or request failed.
    public let error: String?

    public init(kind: Kind, agent: String, state: String, summary: String? = nil, error: String? = nil) {
        self.kind = kind
        self.agent = agent
        self.state = state
        self.summary = summary
        self.error = error
    }

    public var tone: Tone {
        switch (kind, state) {
        case (.task, "completed"), (.request, "replied"): .done
        case (.task, "failed"), (.request, "failed"), (.request, "expired"): .failed
        default: .stopped
        }
    }

    public var title: String {
        switch (kind, state) {
        case (.task, "completed"): "\(agent) finished"
        case (.task, "failed"): "\(agent) failed"
        case (.task, "aborted"): "\(agent) was cancelled"
        case (.task, "interrupted"): "\(agent) was interrupted"
        case (.task, _): "\(agent) \(state)"
        case (.request, "replied"): "\(agent) replied"
        case (.request, _): "Request to \(agent) \(state)"
        }
    }

    /// Why it failed, unless that only restates the title, as "request
    /// expired" does for an expired request.
    public var reason: String? {
        guard let error, error != "request \(state)" else { return nil }
        return error
    }

    /// What follows the title: why it failed, or else what it returned.
    public var detail: String? { reason ?? summary }
}

/// A plain message from the parent or another subagent of the same session.
public struct SubagentMessage: Decodable, Sendable, Equatable {
    /// The message's stable ID, which is also its row's.
    public let id: String
    /// The sender as the card names it.
    public let sender: String
    /// The message, as Markdown.
    public let text: String
    /// The message this one answers, when it names one.
    public let inReplyTo: String?

    public init(id: String, sender: String, text: String, inReplyTo: String? = nil) {
        self.id = id
        self.sender = sender
        self.text = text
        self.inReplyTo = inReplyTo
    }
}

/// A message another session sent to this one (ADR 0080).
public struct PeerMessage: Decodable, Sendable, Equatable {
    /// The sending session, which the card links to.
    public let senderSessionID: String
    /// The sender's name when it had one; the card shows the ID otherwise.
    public let senderName: String?
    /// The message, as Markdown.
    public let text: String

    public init(senderSessionID: String, senderName: String?, text: String) {
        self.senderSessionID = senderSessionID
        self.senderName = senderName
        self.text = text
    }

    /// The sender as the card names it.
    public var sender: String { senderName ?? senderSessionID }
}

extension SessionProjection {
    /// The row for a context message other than a composer command or a
    /// plugin message, or nil when the context is only for the model. The
    /// row's ID is the boundary ID, so a record keeps its row from creation.
    public static func contextRow(_ message: WireTranscriptMessage) -> TranscriptMessage? {
        guard let kind = message.boundaryKind else { return nil }
        let content = boundaryContent(message.content ?? [], kind: kind, source: message.boundarySource)
        // A boundary keeps one row from creation, before and after it joins a
        // turn's history under a new message ID.
        let id = message.boundaryId.flatMap { $0.isEmpty ? nil : $0 } ?? message.id
        let details = message.details.flatMap { try? JSONEncoder().encode($0) }
        switch kind {
        case "summary":
            var summary = visibleText(content)
            if summary.hasPrefix(compactionPrefix) { summary.removeFirst(compactionPrefix.count) }
            summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summary.isEmpty else { return nil }
            return TranscriptMessage(id: id, role: "marker", text: "", tools: [], marker: .compaction(summary: summary))
        case "session_forked":
            guard let id = message.boundaryId, id.hasPrefix(forkPrefix) else { return nil }
            let session = String(id.dropFirst(forkPrefix.count))
            guard PeerSessionPresentation.validSessionID(session) else { return nil }
            return TranscriptMessage(id: id, role: "marker", text: "", tools: [], marker: .fork(sessionID: session))
        case "cwd":
            struct Details: Decodable { let version: Int; let previousCwd: String?; let cwd: String }
            guard let details, let value = try? JSONDecoder().decode(Details.self, from: details),
                  value.version == 1, !value.cwd.isEmpty else { return nil }
            return TranscriptMessage(id: id, role: "marker", text: "", tools: [],
                                     marker: .workingDirectory(path: value.cwd, previous: value.previousCwd))
        case "subagent_inbox":
            struct Details: Decodable {
                let version: Int
                let kind: String
                let from: String?
                let message: String?
                let failure: String?
            }
            guard let details, let value = try? JSONDecoder().decode(Details.self, from: details),
                  value.version == 1, let inboxKind = SubagentInboxMessage.Kind(rawValue: value.kind) else { return nil }
            let from = value.from.flatMap { $0.isEmpty ? nil : $0 }
            if let failure = value.failure, !failure.isEmpty {
                // A request this subagent sent that failed reads as a quiet
                // outcome, as it does in the parent.
                let expired = failure == Self.expiredRequestFailure
                let outcome = SubagentOutcome(kind: .request, agent: from ?? "another subagent", state: expired ? "expired" : "failed",
                                              error: failure)
                return TranscriptMessage(id: id, role: "marker", text: "", tools: [], marker: .subagentOutcomes([outcome]))
            }
            let inbox: SubagentInboxMessage
            if let body = value.message, !body.isEmpty {
                inbox = .init(kind: inboxKind, from: from, text: body, failed: false)
            } else {
                // Older deliveries carry only the model-facing text.
                let text = visibleText(content)
                guard !text.isEmpty else { return nil }
                inbox = .init(kind: inboxKind, from: from, text: text, failed: false)
            }
            return TranscriptMessage(id: id, role: "inbox", text: inbox.text, tools: [], inbox: inbox)
        case "mcp_resource_updated":
            struct Details: Decodable {
                let version: Int
                let server: String
                let uris: [String]
                let more: Int?
            }
            // The details name the boundary's source, which must agree.
            guard let details, let value = try? JSONDecoder().decode(Details.self, from: details), value.version == 1,
                  value.server == message.boundarySource, !value.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !value.uris.isEmpty, !value.uris.contains(where: { $0.isEmpty }), (value.more ?? 0) >= 0 else { return nil }
            return TranscriptMessage(id: id, role: "marker", text: "", tools: [],
                                     marker: .resourcesUpdated(server: value.server, uris: value.uris, more: value.more ?? 0))
        case "peer_message":
            struct Details: Decodable {
                let version: Int
                let messageId: String
                let senderSessionId: String
                let senderName: String?
                let text: String
            }
            // The details repeat the boundary's identity, which must agree.
            guard let details, let value = try? JSONDecoder().decode(Details.self, from: details), value.version == 1,
                  value.messageId == message.boundaryId, value.senderSessionId == message.boundarySource,
                  PeerSessionPresentation.validSessionID(value.senderSessionId),
                  !value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let name = value.senderName.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            let peer = PeerMessage(senderSessionID: value.senderSessionId, senderName: name, text: value.text)
            return TranscriptMessage(id: id, role: "peer", text: peer.text, tools: [], peer: peer)
        case "subagent_message":
            guard let sent = subagentMessage(id: id, content: content, source: message.boundarySource, details: details) else { return nil }
            return TranscriptMessage(id: id, role: "agent_message", text: sent.text, tools: [], agentMessage: sent)
        case "task_result":
            // A background task's outcome (ADR 0091), which its details
            // report; the boundary's source is its key. The row doesn't name
            // the session, which records the task under its own.
            guard let details, let task = BackgroundTaskRecord.result(details: details, source: message.boundarySource, session: "") else { return nil }
            return TranscriptMessage(id: id, role: "task", text: task.summary(), tools: [], task: task)
        case "subagent_result", "subagent_request_result":
            let outcomes = subagentOutcomes(kind == "subagent_result" ? .task : .request, content: content,
                                            source: message.boundarySource, details: details)
            guard !outcomes.isEmpty else { return nil }
            return TranscriptMessage(id: id, role: "marker", text: "", tools: [], marker: .subagentOutcomes(outcomes))
        default:
            return nil
        }
    }

    /// A subagent message from its details, or from its content when the
    /// details leave out the text. The sender falls back to the boundary's
    /// source.
    static func subagentMessage(id: String, content: [WireTranscriptContent], source: String?, details: Data?) -> SubagentMessage? {
        struct Details: Decodable {
            let version: Int
            let messageId: String?
            let sender: String?
            let text: String?
            let inReplyTo: String?
        }
        func present(_ value: String?) -> String? {
            value.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        var value: Details?
        if let details {
            guard let decoded = try? JSONDecoder().decode(Details.self, from: details), decoded.version == 1 else { return nil }
            value = decoded
        }
        guard let sender = present(value?.sender) ?? present(source) else { return nil }
        let messageID = present(value?.messageId) ?? id
        guard let text = present(value?.text) ?? present(subagentMessageBody(content, id: messageID, source: source)) else { return nil }
        return SubagentMessage(id: messageID, sender: sender, text: text, inReplyTo: present(value?.inReplyTo))
    }

    /// The message's body without the "Message … from …:" heading that
    /// leads it. The heading is its own text block, or the first line when
    /// a nested event joined the blocks.
    private static func subagentMessageBody(_ content: [WireTranscriptContent], id: String, source: String?) -> String {
        func heading(_ line: Substring) -> Bool {
            line.hasPrefix("Message ") && line.hasSuffix(":") && line.contains(" from ")
                && (line.hasPrefix("Message \(id) ") || line.hasPrefix("Message submsg_"))
        }
        var text = Substring(visibleText(content))
        text = unframed(text, kind: "subagent_message", source: source)
        let first = text.prefix { $0 != "\n" }
        if heading(first) { text = text.dropFirst(first.count).drop { $0 == "\n" } }
        return String(text)
    }

    /// Text without a leading "[kind from source]" line, which a nested
    /// event's joined content keeps.
    private static func unframed(_ text: Substring, kind: String, source: String?) -> Substring {
        var framing = "[" + kind
        if let source, !source.isEmpty { framing += " from " + source }
        framing += "]"
        guard text.hasPrefix(framing + "\n") || text == framing else { return text }
        return text.dropFirst(framing.count).drop { $0 == "\n" }
    }

    /// The outcomes a version 2 result delivery names. An item without a
    /// structured summary or error keeps the ones its delivered text gives.
    static func subagentOutcomes(_ kind: SubagentOutcome.Kind, content: [WireTranscriptContent], source: String?, details: Data?) -> [SubagentOutcome] {
        struct Details: Decodable {
            struct Item: Decodable {
                let agent: String
                let state: String
                let summary: String?
                let error: String?
            }
            let version: Int
            let items: [Item]
        }
        func present(_ value: String?) -> String? {
            value.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        guard let details, let value = try? JSONDecoder().decode(Details.self, from: details), value.version == 2,
              !value.items.isEmpty,
              value.items.allSatisfy({ present($0.agent) != nil && present($0.state) != nil }) else { return [] }
        let legacy = value.items.contains { present($0.summary) == nil && present($0.error) == nil }
            ? legacyOutcomeText(String(unframed(Substring(visibleText(content)), kind: kind == .task ? "subagent_result" : "subagent_request_result", source: source)),
                                kind: kind, items: value.items.map { ($0.agent, $0.state) })
            : []
        return value.items.enumerated().map { index, item in
            var summary = present(item.summary), error = present(item.error)
            if summary == nil, error == nil, index < legacy.count {
                (summary, error) = legacy[index]
            }
            return SubagentOutcome(kind: kind, agent: item.agent, state: item.state, summary: summary, error: error)
        }
    }

    /// Each item's result and error from a delivery's model-facing text: a
    /// "Subagent … with state …." line per item, in order, then optional
    /// "Result: " and "Error: " parts.
    private static func legacyOutcomeText(_ text: String, kind: SubagentOutcome.Kind, items: [(agent: String, state: String)]) -> [(String?, String?)] {
        let lines = text.components(separatedBy: "\n")
        var starts: [Int] = []
        var line = 0
        for item in items {
            while line < lines.count {
                let candidate = lines[line]
                let matches = kind == .task
                    ? candidate == "Subagent \(item.agent) finished with state \(item.state)."
                    : candidate.hasPrefix("Subagent \(item.agent) replied to request ") && candidate.hasSuffix(" with state \(item.state).")
                line += 1
                if matches { starts.append(line - 1); break }
            }
        }
        guard starts.count == items.count else { return [] }
        return starts.enumerated().map { index, start in
            let end = index + 1 < starts.count ? starts[index + 1] : lines.count
            let body = lines[(start + 1)..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            var result = Substring(body), error: String?
            if let marker = body.range(of: "\nError: ", options: .backwards) {
                error = String(body[marker.upperBound...])
                result = body[..<marker.lowerBound]
            } else if body.hasPrefix("Error: ") {
                error = String(body.dropFirst("Error: ".count))
                result = ""
            }
            let summary = result.hasPrefix("Result: ") ? String(result.dropFirst("Result: ".count)) : nil
            func present(_ value: String?) -> String? {
                value.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            return (present(summary), present(error))
        }
    }

    /// Content without the model-facing "[kind from source]" line that leads
    /// a boundary delivered into the conversation.
    public static func boundaryContent(_ content: [WireTranscriptContent], kind: String, source: String?) -> [WireTranscriptContent] {
        var framing = "[" + kind
        if let source, !source.isEmpty { framing += " from " + source }
        framing += "]"
        guard let first = content.first, first.kind.rawValue == "text", first.text == framing else { return content }
        return Array(content.dropFirst())
    }

    /// The row that closes a turn which didn't complete. One per turn, with
    /// the same identity live and once the turn is stored.
    public static func turnEndRow(turn: String, end: TranscriptMarker.TurnEnd, message: String) -> TranscriptMessage {
        TranscriptMessage(id: turnEndPrefix + turn, role: "marker", text: message, tools: [],
                          marker: .turnEnded(end, message: message))
    }
    public static let turnEndPrefix = "turn-end:"
    /// The failure the server records for a request that expired.
    static let expiredRequestFailure = "request expired"

    private static let compactionPrefix = "[context summary]"
    private static let forkPrefix = "session-fork:"
}
