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
            let inbox: SubagentInboxMessage
            if let failure = value.failure, !failure.isEmpty {
                inbox = .init(kind: inboxKind, from: from, text: failure, failed: true)
            } else if let body = value.message, !body.isEmpty {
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
        default:
            return nil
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

    private static let compactionPrefix = "[context summary]"
    private static let forkPrefix = "session-fork:"
}
