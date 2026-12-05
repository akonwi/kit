import Foundation
import Testing
@testable import Kit

struct SubagentStreamingTests {
    private func page(_ events: [[String: Any]], stream: String = "stream", first: Int = 1, last: Int? = nil, resync: Bool = false) throws -> WireSubagentLiveEventPage {
        try JSONDecoder().decode(WireSubagentLiveEventPage.self, from: JSONSerialization.data(withJSONObject:
            ["streamId": stream, "firstSequence": first, "lastSequence": last ?? events.last?["sequence"] as? Int ?? 0,
             "resyncRequired": resync, "events": events]))
    }
    private func event(_ sequence: Int, _ kind: String, turn: String = "turn", fields: [String: Any] = [:]) -> [String: Any] {
        var result: [String: Any] = ["sequence": sequence, "kind": kind, "turnId": turn]
        result.merge(fields) { _, value in value }
        return result
    }
    private func history(_ messages: [[String: Any]] = []) throws -> WireSubagentTranscript {
        try JSONDecoder().decode(WireSubagentTranscript.self, from: JSONSerialization.data(withJSONObject:
            ["conversationId": "child", "messages": messages]))
    }
    private func message(_ id: String, turn: String = "turn", sequence: Int = 1, role: String = "assistant", content: [[String: Any]], call: String? = nil) -> [String: Any] {
        var value: [String: Any] = ["id": id, "turnId": turn, "sequence": sequence, "role": role,
            "content": content, "createdAt": "", "stopReason": "endTurn"]
        if let call { value["toolCallId"] = call; value["toolName"] = "bash" }
        return value
    }

    @Test func thinkingAndToolsUpdateBeforeTurnSettlesAndReplayDoesNotDuplicate() throws {
        var state = SubagentStreamProjection()
        let events = [event(1, "turn.started"),
            event(2, "message.thinking.delta", fields: ["messageId": "m", "delta": "Checking ownership"]),
            event(3, "tool.started", fields: ["toolCallId": "call", "toolName": "bash"]),
            event(4, "tool.output.delta", fields: ["toolCallId": "call", "toolName": "bash", "text": "first"])]
        #expect(try state.accept(page(events)))
        let running = try state.project(history())
        #expect(running.messages.map(\.role) == ["tools"])
        #expect(running.messages[0].tools[0].output == "first")
        #expect(running.messages[0].tools[0].thinking == "Checking ownership")
        #expect(running.messages[0].tools[0].status == "Running…")
        #expect(running.activity == "Working…")
        #expect(try state.accept(page(events)))
        #expect(try state.project(history()).messages == running.messages)
        #expect(try state.accept(page([event(5, "tool.output.delta", fields: ["toolCallId": "call", "toolName": "bash", "text": " second"])])))
        #expect(try state.project(history()).messages[0].tools[0].output == "first second")
        #expect(try state.accept(page([event(6, "tool.completed", fields: ["toolCallId": "call", "toolName": "bash", "text": "final"]), event(7, "turn.settled") ])))
        let final = try state.project(history())
        #expect(final.messages[0].tools[0].output == "final")
        #expect(final.messages[0].tools[0].status == "Completed")
        #expect(final.activity == nil)
    }

    @Test func requestFromAnotherSubagentShowsAsItsCardBeforeTheTurnIsStored() throws {
        var state = SubagentStreamProjection()
        var created = event(1, "boundary.created", fields: [
            "boundaryId": "inbox_task_1", "boundaryKind": "subagent_inbox", "boundarySource": "subagent",
            "text": "Please review the diff.", "createdAt": "2026-01-01T00:00:00Z",
            "details": ["version": 1, "kind": "request", "from": "scout", "message": "Please review the diff."],
        ])
        created["turnId"] = nil
        #expect(try state.accept(page([created, event(2, "turn.started")])))
        let live = try state.project(history())
        #expect(live.messages.map(\.id) == ["inbox_task_1"])
        #expect(live.messages.first?.inbox == SubagentInboxMessage(kind: .request, from: "scout", text: "Please review the diff.", failed: false))

        let stored = try history([["id": "message_inbox", "turnId": "turn", "sequence": 1, "role": "context", "createdAt": "",
            "boundaryId": "inbox_task_1", "boundaryKind": "subagent_inbox", "boundarySource": "subagent",
            "details": ["version": 1, "kind": "request", "from": "scout", "message": "Please review the diff."],
            "content": [["kind": "text", "text": "[subagent_inbox from subagent]"], ["kind": "text", "text": "Please review the diff."]]]])
        #expect(try state.project(stored).messages.map(\.id) == ["inbox_task_1"])

        var invalid = SubagentStreamProjection()
        created["boundaryId"] = nil
        #expect(throws: ClientError.self) { try invalid.accept(page([created])) }
    }

    @Test func failedRequestShowsAsAnOutcomeBeforeTheTurnIsStored() throws {
        var state = SubagentStreamProjection()
        var created = event(1, "boundary.created", fields: [
            "boundaryId": "inbox_task_2", "boundaryKind": "subagent_inbox", "boundarySource": "subagent",
            "text": "Subagent request subrequest_2 failed: request expired", "createdAt": "2026-01-01T00:00:00Z",
            "details": ["version": 1, "kind": "reply", "from": "Reviewer", "failure": "request expired"],
        ])
        created["turnId"] = nil
        #expect(try state.accept(page([created, event(2, "turn.started")])))
        let live = try state.project(history()).messages
        #expect(live.map(\.id) == ["inbox_task_2"])
        #expect(live.map(\.marker) == [.subagentOutcomes([SubagentOutcome(kind: .request, agent: "Reviewer", state: "expired",
                                                                             error: "request expired")])])
        #expect(live.first?.inbox == nil)
    }

    @Test func plainMessageShowsAsItsCardWhenItsDetailsLeaveOutTheText() throws {
        var state = SubagentStreamProjection()
        // A nested event joins the heading and body blocks with a newline.
        var created = event(1, "boundary.created", fields: [
            "boundaryId": "submsg_1", "boundaryKind": "subagent_message", "boundarySource": "Main",
            "text": "Message submsg_1 from Main:\nCheck the release notes.\n\nThen report back.", "createdAt": "2026-01-01T00:00:00Z",
            "details": ["version": 1, "messageId": "submsg_1", "sender": "Main"],
        ])
        created["turnId"] = nil
        #expect(try state.accept(page([created, event(2, "turn.started")])))
        let live = try state.project(history())
        #expect(live.messages.map(\.id) == ["submsg_1"])
        #expect(live.messages.first?.agentMessage == SubagentMessage(id: "submsg_1", sender: "Main",
                                                                     text: "Check the release notes.\n\nThen report back."))

        let stored = try history([["id": "message_post", "turnId": "turn", "sequence": 1, "role": "context", "createdAt": "",
            "boundaryId": "submsg_1", "boundaryKind": "subagent_message", "boundarySource": "Main",
            "details": ["version": 1, "messageId": "submsg_1", "sender": "Main", "text": "Check the release notes.\n\nThen report back."],
            "content": [["kind": "text", "text": "[subagent_message from Main]"], ["kind": "text", "text": "Message submsg_1 from Main:"],
                        ["kind": "text", "text": "Check the release notes.\n\nThen report back."]]]])
        let durable = try state.project(stored).messages
        #expect(durable.map(\.id) == ["submsg_1"])
        #expect(durable.first?.agentMessage == live.messages.first?.agentMessage)
    }

    @Test func proseIsBufferedAndDurableCompletionWins() throws {
        var state = SubagentStreamProjection()
        #expect(try state.accept(page([event(1, "message.text.delta", fields: ["messageId": "m", "delta": "Hello"]) ])))
        #expect(try state.project(history()).messages.isEmpty)
        #expect(try state.accept(page([event(2, "message.completed", fields: ["messageId": "m"])])))
        #expect(try state.project(history()).messages.map(\.text) == ["Hello"])
        let stored = try history([message("m", content: [["kind": "text", "text": "Hello world"]])])
        #expect(try state.project(stored).messages.map(\.text) == ["Hello world"])
    }

    @Test func repeatedToolIDsInDifferentTurnsRemainIndependent() throws {
        var state = SubagentStreamProjection()
        let stored = try history([
            message("a", content: [["kind": "toolCall", "toolCallId": "call", "toolName": "bash", "arguments": "{}"]]),
            message("b", sequence: 2, role: "tool", content: [["kind": "text", "text": "old"]], call: "call")])
        #expect(try state.accept(page([event(1, "tool.started", turn: "next", fields: ["toolCallId": "call", "toolName": "bash"]),
            event(2, "tool.output.delta", turn: "next", fields: ["toolCallId": "call", "toolName": "bash", "text": "new"]) ])))
        let result = try state.project(stored)
        #expect(result.messages.count == 2)
        #expect(result.messages.flatMap(\.tools).map(\.output) == ["old", "new"])
        #expect(Set(result.messages.flatMap(\.tools).map(\.id)).count == 2)
    }

    @Test func cursorResetsOnGapsReplacementAndExpiredRetention() throws {
        var state = SubagentStreamProjection()
        #expect(try state.accept(page([event(10, "turn.started")], first: 10)))
        #expect(state.cursor == 10)
        #expect(try state.accept(page([event(12, "turn.started")], first: 10)) == false)
        #expect(state.cursor == 0)
        #expect(try state.accept(page([event(12, "turn.started")], first: 12)))
        #expect(try state.accept(page([], stream: "replacement", first: 1, last: 2, resync: true)) == false)
        #expect(state.stream == "")
        #expect(try state.accept(page([event(1, "turn.started")], stream: "replacement")))
    }
}
