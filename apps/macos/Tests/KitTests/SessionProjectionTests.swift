import Foundation
import KitPresentation
import KitTranscript
import Testing
@testable import Kit

struct SessionProjectionTests {
    private func message(_ id: String, turn: String = "turn", role: String = "assistant",
                         content: [[String: Any]] = [], callID: String? = nil, boundary: String? = nil,
                         source: String? = nil, boundaryID: String? = nil,
                         details: [String: Any]? = nil, stopReason: String? = nil,
                         error: String? = nil) throws -> WireTranscriptMessage {
        var value: [String: Any] = ["id": id, "turnId": turn, "sequence": 1, "role": role,
                                    "content": content, "createdAt": ""]
        if let stopReason { value["stopReason"] = stopReason }
        if let error { value["errorMessage"] = error }
        if let callID { value["toolCallId"] = callID }
        if let boundary { value["boundaryKind"] = boundary }
        if let source { value["boundarySource"] = source }
        if let boundaryID { value["boundaryId"] = boundaryID }
        if let details { value["details"] = details }
        return try JSONDecoder().decode(WireTranscriptMessage.self, from: JSONSerialization.data(withJSONObject: value))
    }
    private func call(_ id: String) -> [String: Any] {
        ["kind": "toolCall", "toolCallId": id, "toolName": "read", "arguments": "{}"]
    }
    @Test func sessionInputsProjectWhenPresent() throws {
        func info(_ inputs: [String]?) throws -> WireSessionInfo {
            var value: [String: Any] = ["id": "session_test", "cwd": "/repo", "model": "test/echo", "thinkingLevel": "off",
                                        "configurationRevision": 1, "createdAt": "", "updatedAt": ""]
            if let inputs { value["inputs"] = inputs }
            return try JSONDecoder().decode(WireSessionInfo.self, from: JSONSerialization.data(withJSONObject: value))
        }
        #expect(try SessionProjection.summary(info(["text"])).inputs == ["text"])
        #expect(try SessionProjection.summary(info(["text", "image"])).inputs == ["text", "image"])
        #expect(try SessionProjection.summary(info(nil)).inputs == nil)
    }
    @Test func consecutiveCallsShareSummaryInCallOrder() throws {
        let rows = try SessionProjection.transcript([
            message("a", content: [call("one"), call("two")]),
            message("r2", role: "tool", content: [["kind": "text", "text": "Second"]], callID: "two"),
            message("r1", role: "tool", content: [["kind": "text", "text": "First"]], callID: "one"),
            message("b", content: [call("three")]),
            message("final", content: [["kind": "text", "text": "Done"]])
        ])
        #expect(rows.map(\.role) == ["tools", "assistant"])
        #expect(rows[0].id == "tools-one")
        #expect(rows[0].tools.map(\.id) == ["one", "two", "three"])
        #expect(rows[0].tools.map(\.output) == ["First", "Second", ""])
        #expect(rows[0].tools[0].arguments == "{}")
        #expect(rows[1].text == "Done")
    }
    @Test func turnsThatEndEarlyCloseWithTheirReason() throws {
        let rows = try SessionProjection.transcript([
            message("q1", turn: "one", role: "user", content: [["kind": "text", "text": "Read it"]]),
            message("a1", turn: "one", content: [call("read")], stopReason: "error", error: "Provider unavailable"),
            message("q2", turn: "two", role: "user", content: [["kind": "text", "text": "Again"]]),
            message("a2", turn: "two", content: [["kind": "text", "text": "Partial"]], stopReason: "aborted",
                    error: "Request was aborted"),
            message("q3", turn: "three", role: "user", content: [["kind": "text", "text": "Fine"]]),
            message("a3", turn: "three", content: [["kind": "text", "text": "Done"]], stopReason: "stop", error: "  "),
        ], finished: { _ in true })
        #expect(rows.map(\.id) == ["q1", "tools-read", "turn-end:one", "q2", "a2", "turn-end:two", "q3", "a3"])
        #expect(rows[2].marker == .turnEnded(.failed, message: "Provider unavailable"))
        #expect(rows[5].marker == .turnEnded(.stopped, message: "Request was aborted"))
        #expect(rows[5].text == "Request was aborted") // Copied with the transcript.
    }
    @Test func onlyAFinishedTurnsLastReplySaysHowItEnded() throws {
        let source = [
            // Retried, then recovered.
            try message("q1", turn: "one", role: "user", content: [["kind": "text", "text": "Go"]]),
            try message("a1", turn: "one", stopReason: "error", error: "overloaded"),
            try message("a1b", turn: "one", content: [["kind": "text", "text": "Done"]], stopReason: "stop"),
            // Retried, then gave up.
            try message("q2", turn: "two", role: "user", content: [["kind": "text", "text": "Again"]]),
            try message("a2", turn: "two", stopReason: "error", error: "overloaded"),
            try message("a2b", turn: "two", content: [call("read")], stopReason: "toolUse"),
            try message("r2", turn: "two", role: "tool", content: [["kind": "text", "text": "x"]], callID: "read"),
            try message("a2c", turn: "two", stopReason: "error", error: "rate limited"),
            // Still running: waiting out a retry.
            try message("q3", turn: "three", role: "user", content: [["kind": "text", "text": "Now"]]),
            try message("a3", turn: "three", stopReason: "error", error: "overloaded"),
        ]
        let rows = try SessionProjection.transcript(source, finished: { $0 != "three" })
        #expect(rows.map(\.id) == ["q1", "a1b", "q2", "tools-read", "turn-end:two", "q3"])
        #expect(rows[4].marker == .turnEnded(.failed, message: "rate limited"))
        // Rows the live stream showed keep their label; one with no stored turn still closes the transcript.
        let carried = [SessionProjection.turnEndRow(turn: "two", end: .interrupted, message: "Server restarted"),
                       SessionProjection.turnEndRow(turn: "four", end: .failed, message: "No model")]
        let refreshed = try SessionProjection.transcript(source, finished: { $0 != "three" }, carried: carried)
        #expect(refreshed.map(\.id) == ["q1", "a1b", "q2", "tools-read", "turn-end:two", "q3", "turn-end:four"])
        #expect(refreshed[4].marker == .turnEnded(.interrupted, message: "Server restarted"))
        // Without `finished`, as for one live record, no turn closes.
        #expect(try SessionProjection.transcript(source).allSatisfy { $0.marker == nil })
    }
    @Test func promptCommandMessagesShowTheirInvocation() throws {
        let rows = try SessionProjection.transcript([
            message("command", role: "user", content: [["kind": "promptCommand", "name": "claude-fix", "arguments": "123 high",
                "source": "claude_project", "text": "Pretend to fix issue #123 at high priority."]]),
            message("bare", turn: "next", role: "user", content: [["kind": "promptCommand", "name": "claude-ping",
                "source": "claude_project", "text": "Reply with pong."]])
        ])
        #expect(rows.map(\.role) == ["user", "user"])
        #expect(rows.map(\.text) == ["/claude-fix 123 high", "/claude-ping"])
    }
    @Test func textAndTurnBoundariesPreserveOrder() throws {
        let rows = try SessionProjection.transcript([
            message("a", content: [call("one"), ["kind": "text", "text": "Next step"], call("two")]),
            message("b", turn: "next", content: [call("three")]),
            message("user", turn: "next", role: "user", content: [["kind": "text", "text": "Continue"]]),
            message("c", turn: "next", content: [call("four")])
        ])
        #expect(rows.map(\.role) == ["tools", "assistant", "tools", "tools", "user", "tools"])
        #expect(rows.map { $0.tools.map(\.id) } == [["one"], [], ["two"], ["three"], [], ["four"]])
        #expect(rows[1].text == "Next step")
        #expect(rows[4].text == "Continue")
    }
    @Test func retainedResultWithoutCallHasSummary() throws {
        let rows = try SessionProjection.transcript([
            message("result", role: "tool", content: [["kind": "text", "text": "Retained output"]], callID: "old")
        ])
        #expect(rows.map(\.role) == ["tools"])
        #expect(rows[0].tools[0].output == "Retained output")
    }
    @Test func historicalThinkingBelongsToFollowingTool() throws {
        let rows = try SessionProjection.transcript([
            message("a", content: [["kind": "thinking", "text": "Inspect first"], call("one"),
                                   ["kind": "thinking", "text": "Inspect next"], call("two")])
        ])
        #expect(rows.map(\.role) == ["tools"])
        #expect(rows[0].tools.compactMap(\.thinking) == ["Inspect first", "Inspect next"])
    }

    private func framed(_ kind: String, from source: String, _ text: String) -> [[String: Any]] {
        [["kind": "text", "text": "[\(kind) from \(source)]"], ["kind": "text", "text": text]]
    }

    @Test func contextTheUserCausedBecomesMarkersAndModelContextHasNoRow() throws {
        let fork = "session_" + String(repeating: "a", count: 32)
        let rows = try SessionProjection.transcript([
            message("user", role: "user", content: [["kind": "text", "text": "Review this"]]),
            message("call", content: [call("review")]),
            message("child", role: "context", content: framed("subagent_result", from: "subagent", "Subagent result"),
                    boundary: "subagent_result", source: "subagent", boundaryID: "mailbox_1"),
            message("request", role: "context", content: framed("subagent_request_result", from: "subagent", "Reply"),
                    boundary: "subagent_request_result", source: "subagent", boundaryID: "mailbox_2"),
            message("query", role: "context", content: [["kind": "text", "text": "Peer question"]], boundary: "peer_query", boundaryID: "peer_1"),
            message("result", role: "context", content: [["kind": "text", "text": "Peer reply"]], boundary: "peer_result", boundaryID: "peer_2"),
            message("pr", role: "context", content: framed("pull_request_status", from: "github", "PR #12: checks passed"),
                    boundary: "pull_request_status", source: "github", boundaryID: "pr_1"),
            message("future", role: "context", content: [["kind": "text", "text": "Something new"]], boundary: "future_kind", boundaryID: "future_1"),
            message("compact", role: "context", content: [["kind": "text", "text": "[context summary]\n## Goal\nShip it."]],
                    boundary: "summary", source: "compaction"),
            message("forked", role: "context",
                    content: framed("session_forked", from: "session-manager", "This session was forked into session \(fork)."),
                    boundary: "session_forked", source: "session-manager", boundaryID: "session-fork:" + fork),
            message("moved", role: "context", content: framed("cwd", from: "user", "The user changed this session's working directory."),
                    boundary: "cwd", source: "user", boundaryID: "cwd:mutation_1",
                    details: ["version": 1, "previousCwd": "/repo", "cwd": "/repo-terminal"]),
            message("reply", content: [["kind": "text", "text": "Review complete"]])
        ])
        // A boundary's row is keyed by its boundary ID, which it keeps from creation.
        #expect(rows.map(\.id) == ["user", "tools-review", "compact", "session-fork:" + fork, "cwd:mutation_1", "reply"])
        #expect(rows.map(\.role) == ["user", "tools", "marker", "marker", "marker", "assistant"])
        #expect(rows.map(\.marker) == [nil, nil, .compaction(summary: "## Goal\nShip it."), .fork(sessionID: fork),
                                       .workingDirectory(path: "/repo-terminal", previous: "/repo"), nil])
    }

    @MainActor @Test func transcriptTableRowsKeepMarkersAndInboxMessages() {
        let marker = TranscriptMessage(id: "moved", role: "marker", text: "", tools: [],
                                       marker: .workingDirectory(path: "/repo-terminal", previous: "/repo"))
        let inbox = SubagentInboxMessage(kind: .reply, from: "tester", text: "Yes.", failed: false)
        let reply = TranscriptMessage(id: "answered", role: "inbox", text: "Yes.", tools: [], inbox: inbox)
        #expect(NativeTranscriptCoordinator.row(from: marker) == TranscriptMessage(id: "message:moved", role: "marker", text: "", tools: [],
                                                                                 marker: .workingDirectory(path: "/repo-terminal", previous: "/repo")))
        #expect(NativeTranscriptCoordinator.row(from: reply) == TranscriptMessage(id: "message:answered", role: "inbox", text: "Yes.", tools: [], inbox: inbox))
    }

    @Test func messagesFromAnotherSubagentNameTheSenderWithoutTheModelInstructions() throws {
        let request = "Subagent request subrequest_1 from reviewer:\nIs shell exit covered?\nUse subagent_reply with this receipt to answer."
        let rows = try SessionProjection.transcript([
            message("asked", turn: "t1", role: "context", content: framed("subagent_inbox", from: "subagent", request),
                    boundary: "subagent_inbox", source: "subagent", boundaryID: "inbox_task_1",
                    details: ["version": 1, "receipt": "subrequest_1", "kind": "request", "from": "reviewer", "message": "Is shell exit covered?"]),
            message("answered", turn: "t2", role: "context", content: framed("subagent_inbox", from: "subagent", "Subagent reply…"),
                    boundary: "subagent_inbox", source: "subagent", boundaryID: "inbox_task_2",
                    details: ["version": 1, "receipt": "subrequest_2", "kind": "reply", "from": "tester", "message": "Yes."]),
            message("failed", turn: "t3", role: "context", content: framed("subagent_inbox", from: "subagent", "Subagent request subrequest_3 failed: request expired"),
                    boundary: "subagent_inbox", source: "subagent", boundaryID: "inbox_task_3",
                    details: ["version": 1, "receipt": "subrequest_3", "kind": "reply", "from": "tester", "failure": "request expired"]),
            message("older", turn: "t4", role: "context", content: framed("subagent_inbox", from: "subagent", "Subagent reply to subrequest_4 from tester:\nDone."),
                    boundary: "subagent_inbox", source: "subagent", boundaryID: "inbox_task_4",
                    details: ["version": 1, "receipt": "subrequest_4", "kind": "reply"]),
            message("unavailable", turn: "t5", role: "context", content: framed("subagent_inbox", from: "subagent", "Subagent request subrequest_5 failed: recipient unavailable"),
                    boundary: "subagent_inbox", source: "subagent", boundaryID: "inbox_task_5",
                    details: ["version": 1, "receipt": "subrequest_5", "kind": "reply", "failure": "recipient unavailable"])
        ])
        // A failed request reads as a quiet outcome; requests and replies keep their cards.
        #expect(rows.map(\.id) == ["inbox_task_1", "inbox_task_2", "inbox_task_3", "inbox_task_4", "inbox_task_5"])
        #expect(rows.map(\.role) == ["inbox", "inbox", "marker", "inbox", "marker"])
        #expect(rows.map(\.inbox) == [
            SubagentInboxMessage(kind: .request, from: "reviewer", text: "Is shell exit covered?", failed: false),
            SubagentInboxMessage(kind: .reply, from: "tester", text: "Yes.", failed: false),
            nil,
            SubagentInboxMessage(kind: .reply, from: nil, text: "Subagent reply to subrequest_4 from tester:\nDone.", failed: false),
            nil
        ])
        let expired = SubagentOutcome(kind: .request, agent: "tester", state: "expired", error: "request expired")
        let unavailable = SubagentOutcome(kind: .request, agent: "another subagent", state: "failed", error: "recipient unavailable")
        #expect(rows.map(\.marker) == [nil, nil, .subagentOutcomes([expired]), nil, .subagentOutcomes([unavailable])])
        #expect([expired, unavailable].map(\.title) == ["Request to tester expired", "Request to another subagent failed"])
        #expect([expired, unavailable].map(\.tone) == [.failed, .failed])
        // An expired request's recorded failure only restates its title.
        #expect([expired, unavailable].map(\.reason) == [nil, "recipient unavailable"])
    }

    @Test func peerMessagesProjectAsCardsFromTheirSender() throws {
        let sender = "session_" + String(repeating: "b", count: 32)
        func peer(_ id: String, details: [String: Any]) throws -> WireTranscriptMessage {
            try message(id, turn: "t_" + id, role: "context",
                    content: framed("peer_message", from: sender, "Message \(id) from session \(sender):\nRun the tests."),
                    boundary: "peer_message", source: sender, boundaryID: id, details: details)
        }
        let rows = try SessionProjection.transcript([
            try peer("peermsg_1", details: ["version": 1, "messageId": "peermsg_1", "senderSessionId": sender,
                                        "senderName": "Coordinator", "text": "Run the **API** tests."]),
            try message("reply", turn: "t_peermsg_1", content: [["kind": "text", "text": "Two fail."]]),
            try peer("peermsg_2", details: ["version": 1, "messageId": "peermsg_2", "senderSessionId": sender,
                                        "inReplyTo": "peermsg_0", "text": "Thanks."]),
            try peer("peermsg_3", details: ["version": 2, "messageId": "peermsg_3", "senderSessionId": sender, "text": "Later format"]),
            try peer("peermsg_4", details: ["version": 1, "messageId": "peermsg_4", "senderSessionId": "session_partial", "text": "Bad sender"]),
            // Details that disagree with their boundary's identity.
            try peer("peermsg_5", details: ["version": 1, "messageId": "peermsg_6", "senderSessionId": sender, "text": "Another message"]),
            try peer("peermsg_7", details: ["version": 1, "messageId": "peermsg_7", "senderSessionId": "session_" + String(repeating: "d", count: 32),
                                            "text": "Another sender"])
        ])
        #expect(rows.map(\.id) == ["peermsg_1", "reply", "peermsg_2"])
        #expect(rows.map(\.role) == ["peer", "assistant", "peer"])
        #expect(rows.map(\.peer) == [
            PeerMessage(senderSessionID: sender, senderName: "Coordinator", text: "Run the **API** tests."),
            nil,
            PeerMessage(senderSessionID: sender, senderName: nil, text: "Thanks.")
        ])
        #expect(rows.compactMap(\.peer).map(\.sender) == ["Coordinator", sender])
        #expect(rows[0].text == "Run the **API** tests.")
    }

    @Test func subagentMessagesProjectAsCardsFromTheirSender() throws {
        func post(_ id: String, source: String = "Reviewer", heading: String? = nil, body: String = "The notes are ready.",
                  details: [String: Any]?) throws -> WireTranscriptMessage {
            try message("m_" + id, turn: "t_" + id, role: "context",
                        content: framed("subagent_message", from: source, heading ?? "Message \(id) from \(source):")
                            + [["kind": "text", "text": body]],
                        boundary: "subagent_message", source: source, boundaryID: id, details: details)
        }
        let rows = try SessionProjection.transcript([
            try post("submsg_1", details: ["version": 1, "messageId": "submsg_1", "sender": "Reviewer",
                                           "text": "The **release notes** are ready."]),
            // A reply's heading names what it answers; the text left the details.
            try post("submsg_2", source: "Main", heading: "Message submsg_2 from Main, in reply to submsg_1:", body: "Thanks.",
                     details: ["version": 1, "messageId": "submsg_2", "sender": "Main", "inReplyTo": "submsg_1"]),
            // A sender the details leave out is the boundary's source.
            try post("submsg_3", source: "scout", details: ["version": 1, "messageId": "submsg_3", "text": "Found it."]),
            try post("submsg_4", details: ["version": 2, "messageId": "submsg_4", "sender": "Reviewer", "text": "Later format"])
        ])
        #expect(rows.map(\.id) == ["submsg_1", "submsg_2", "submsg_3"])
        #expect(rows.map(\.role) == ["agent_message", "agent_message", "agent_message"])
        #expect(rows.map(\.agentMessage) == [
            SubagentMessage(id: "submsg_1", sender: "Reviewer", text: "The **release notes** are ready."),
            SubagentMessage(id: "submsg_2", sender: "Main", text: "Thanks.", inReplyTo: "submsg_1"),
            SubagentMessage(id: "submsg_3", sender: "scout", text: "Found it.")
        ])
        #expect(rows.map(\.text) == ["The **release notes** are ready.", "Thanks.", "Found it."])
    }

    @Test func subagentResultsProjectAsOutcomeMarkers() throws {
        func delivered(_ id: String, kind: String = "subagent_result", text: String, items: [[String: Any]]) throws -> WireTranscriptMessage {
            try message("m_" + id, turn: "t_" + id, role: "context", content: framed(kind, from: "subagent", text),
                        boundary: kind, source: "subagent", boundaryID: id, details: ["version": 2, "items": items])
        }
        let rows = try SessionProjection.transcript([
            try delivered("mailbox_1", text: "Subagent Reviewer finished with state completed.\nResult: Checked all links.",
                          items: [["agent": "Reviewer", "state": "completed", "summary": "Checked all release-note links."]]),
            // A delivery before structured items keeps each item's result and error from its text.
            try delivered("mailbox_2", text: """
                Subagent scout finished with state completed.
                Result: First line.

                Second paragraph.

                Subagent tester finished with state failed.
                Error: provider timed out
                """, items: [["agent": "scout", "state": "completed"], ["agent": "tester", "state": "failed"]]),
            try delivered("mailbox_3", text: "Subagent ops finished with state aborted.", items: [["agent": "ops", "state": "aborted"]]),
            try delivered("mailbox_4", kind: "subagent_request_result",
                          text: "Subagent Reviewer replied to request subrequest_1 with state expired.\nError: request expired",
                          items: [["agent": "Reviewer", "state": "expired"]]),
            try delivered("mailbox_5", kind: "subagent_request_result",
                          text: "Subagent Reviewer replied to request subrequest_2 with state replied.\nResult: Looks right.",
                          items: [["agent": "Reviewer", "state": "replied", "summary": "Looks right."]]),
            try delivered("mailbox_6", text: "Subagent nobody finished.", items: [["agent": "", "state": "completed"]])
        ])
        #expect(rows.map(\.id) == ["mailbox_1", "mailbox_2", "mailbox_3", "mailbox_4", "mailbox_5"])
        #expect(rows.map(\.role) == ["marker", "marker", "marker", "marker", "marker"])
        let outcomes = [
            SubagentOutcome(kind: .task, agent: "Reviewer", state: "completed", summary: "Checked all release-note links."),
            SubagentOutcome(kind: .task, agent: "scout", state: "completed", summary: "First line.\n\nSecond paragraph."),
            SubagentOutcome(kind: .task, agent: "tester", state: "failed", error: "provider timed out"),
            SubagentOutcome(kind: .task, agent: "ops", state: "aborted"),
            SubagentOutcome(kind: .request, agent: "Reviewer", state: "expired", error: "request expired"),
            SubagentOutcome(kind: .request, agent: "Reviewer", state: "replied", summary: "Looks right.")
        ]
        #expect(rows.map(\.marker) == [.subagentOutcomes([outcomes[0]]), .subagentOutcomes([outcomes[1], outcomes[2]]),
                                       .subagentOutcomes([outcomes[3]]), .subagentOutcomes([outcomes[4]]), .subagentOutcomes([outcomes[5]])])
        #expect(outcomes.map(\.title) == ["Reviewer finished", "scout finished", "tester failed", "ops was cancelled",
                                          "Request to Reviewer expired", "Reviewer replied"])
        #expect(outcomes.map(\.tone) == [.done, .done, .failed, .stopped, .failed, .done])
        #expect(outcomes.map(\.detail) == ["Checked all release-note links.", "First line.\n\nSecond paragraph.",
                                           "provider timed out", nil, nil, "Looks right."])
    }

    @Test func subagentPostsShowTheirRecipientAndDelivery() throws {
        func post(_ name: String, _ arguments: String, _ output: String) -> ToolPresentation {
            ToolPresentation(ToolActivity(id: name, name: name, summary: "", output: output, arguments: arguments, failed: false))
        }
        let tools = [
            post("subagent", #"{"action":"post","agent":"Reviewer","message":"Check the notes."}"#,
                 #"{"action":"post","messageId":"submsg_1","delivery":"queued"}"#),
            post("subagent_post", #"{"message":"Done."}"#, #"{"messageId":"submsg_2","delivery":"started"}"#),
            post("subagent_post", #"{"agent":"parent","message":"Ready?"}"#, #"{"messageId":"submsg_3","delivery":"queued"}"#),
            post("subagent_post", #"{"message":"Busy?"}"#, #"{"messageId":"submsg_4","delivery":"pending"}"#)
        ]
        #expect(tools.map(\.title) == ["Message agent", "Message agent", "Message agent", "Message agent"])
        #expect(tools.map(\.chip) == ["Reviewer", "Main", "parent", "Main"])
        #expect(tools.map(\.facts) == [[ToolFact(text: "Queued", monospaced: false)], [ToolFact(text: "Delivered", monospaced: false)],
                                        [ToolFact(text: "Queued", monospaced: false)], [ToolFact(text: "Delivered · busy", monospaced: false)]])
        #expect(tools.map(\.header) == ["Check the notes.", "Done.", "Ready?", "Busy?"])
        #expect(tools.map(\.isSubagentPost) == [true, true, true, true])
        #expect(tools.map(\.showsDuration) == [false, false, false, false])
        #expect(tools.map(\.link) == [.agent("Reviewer"), nil, nil, nil])
    }

    @Test func mcpResourceUpdatesProjectAsMarkersNamingTheirServer() throws {
        func update(_ id: String, details: [String: Any]) throws -> WireTranscriptMessage {
            try message(id, turn: "t_" + id, role: "context",
                        content: framed("mcp_resource_updated", from: "filesystem", "The filesystem MCP server says these subscribed resources changed:"),
                        boundary: "mcp_resource_updated", source: "filesystem", boundaryID: id, details: details)
        }
        let rows = try SessionProjection.transcript([
            try update("mcpupdate_1", details: ["version": 1, "server": "filesystem", "uris": ["file:///kit/docs/release.md"]]),
            try update("mcpupdate_2", details: ["version": 1, "server": "filesystem",
                                                "uris": ["file:///kit/docs/release.md", "file:///kit/CHANGELOG.md"], "more": 3]),
            try update("mcpupdate_3", details: ["version": 2, "server": "filesystem", "uris": ["file:///a.md"]]),
            // Details that disagree with their boundary's source.
            try update("mcpupdate_4", details: ["version": 1, "server": "github", "uris": ["file:///a.md"]]),
            try update("mcpupdate_5", details: ["version": 1, "server": "filesystem", "uris": [String]()])
        ])
        #expect(rows.map(\.id) == ["mcpupdate_1", "mcpupdate_2"])
        #expect(rows.map(\.role) == ["marker", "marker"])
        #expect(rows.map(\.marker) == [
            .resourcesUpdated(server: "filesystem", uris: ["file:///kit/docs/release.md"], more: 0),
            .resourcesUpdated(server: "filesystem", uris: ["file:///kit/docs/release.md", "file:///kit/CHANGELOG.md"], more: 3)
        ])
    }

    /// Transcripts from earlier servers keep their peer query rows (ADR 0080).
    @Test func earlierServersPeerQueriesKeepTheirRows() throws {
        let peer = "session_" + String(repeating: "e", count: 32)
        func peerCall(_ id: String, _ arguments: String) -> [String: Any] {
            ["kind": "toolCall", "toolCallId": id, "toolName": "peer_session", "arguments": arguments]
        }
        func result(_ id: String, _ output: String) throws -> WireTranscriptMessage {
            try message("r_" + id, role: "tool", content: [["kind": "text", "text": output]], callID: id)
        }
        let rows = try SessionProjection.transcript([
            message("calls", content: [
                peerCall("ask", #"{"action":"send","sessionId":"\#(peer)","message":"Which tests fail?"}"#),
                peerCall("inspect", #"{"action":"inspect","requestId":"peer_1"}"#),
                peerCall("wait", #"{"action":"wait","requestId":"peer_1","timeoutSeconds":30}"#)
            ]),
            result("ask", #"{"action":"send","request":{"recipientSessionId":"\#(peer)","state":"queued"}}"#),
            result("inspect", #"{"action":"inspect","request":{"recipientSessionId":"\#(peer)","state":"processing"}}"#),
            result("wait", #"{"action":"wait","request":{"recipientSessionId":"\#(peer)","state":"completed","result":"Two fail."}}"#),
            message("query", turn: "asked", role: "context", content: [["kind": "text", "text": "Peer question"]],
                    boundary: "peer_query", source: peer, boundaryID: "peer_1"),
            message("answer", turn: "asked", content: [["kind": "text", "text": "Two fail."]]),
            message("result", turn: "result", role: "context", content: [["kind": "text", "text": "Peer reply"]],
                    boundary: "peer_result", source: peer, boundaryID: "peer_2")
        ])
        #expect(rows.map(\.id) == ["tools-ask", "answer"])
        #expect(rows.map(\.role) == ["tools", "assistant"])
        let tools = rows[0].tools.map { ToolPresentation($0) }
        #expect(tools.map(\.title) == ["Ask session", "Inspect peer query", "Wait for peer query"])
        #expect(tools.map(\.chip) == ["Which tests fail?", "peer_1", "peer_1"])
        #expect(tools.map(\.facts) == [[ToolFact(text: "Queued", monospaced: false)],
                                        [ToolFact(text: "Processing", monospaced: false)], []])
        #expect(tools.map(\.link) == [.session(peer), .session(peer), .session(peer)])
    }

    @Test func pluginMessagesProjectAsAttributedPluginRows() throws {
        let rows = try SessionProjection.transcript([
            message("pluginmsg_a", turn: "turn_plugin", role: "context",
                    content: [["kind": "text", "text": "Continue the autoresearch loop.\n\nLog each result."]],
                    boundary: "plugin_message", source: "autoresearch"),
            message("call", turn: "turn_plugin", content: [call("read")]),
            message("reply", turn: "turn_plugin", content: [["kind": "text", "text": "Experiment 3 kept."]])
        ])
        #expect(rows.map(\.id) == ["pluginmsg_a", "tools-read", "reply"])
        #expect(rows.map(\.role) == ["plugin", "tools", "assistant"])
        #expect(rows[0].text == "Continue the autoresearch loop.\n\nLog each result.")
        #expect(rows[0].plugin == PluginMessageOrigin(pluginID: "autoresearch", turnID: "turn_plugin"))
        #expect(PluginMessageRow.summary(rows[0].text) == "Continue the autoresearch loop.")
        #expect(PluginMessageRow.summary("\n## Next step\n\nRead `autoresearch.md` first.") == "Next step")
        #expect(PluginMessageRow.summary("Read `autoresearch.md` and **log** it.") == "Read autoresearch.md and log it.")
        #expect(throws: ClientError.self) {
            try SessionProjection.transcript([message("pluginmsg_b", role: "context",
                content: [["kind": "text", "text": "Unattributed"]], boundary: "plugin_message")])
        }
    }

}
