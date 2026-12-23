import Foundation
import KitPresentation
import KitTranscript
import Testing
@testable import Kit
@testable import KitClient

struct SessionEventProjectionTests {
    private func snapshot() throws -> WireSessionSnapshot {
        let json = #"{"session":{"id":"s","name":"Test","cwd":"/tmp","model":"m","thinkingLevel":"high","configurationRevision":0,"createdAt":"","updatedAt":""},"usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"reasoning":0,"totalTokens":0,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"followUps":{"count":0}}"#
        return try JSONDecoder().decode(WireSessionSnapshot.self, from: Data(json.utf8))
    }
    private func event(_ kind: String, _ fields: [String: Any] = [:]) throws -> WireSessionEvent {
        var json: [String: Any] = ["streamId": "stream", "sequence": 1, "sessionId": "s", "turnId": "t", "kind": kind]
        json.merge(fields) { _, new in new }
        return try JSONDecoder().decode(WireSessionEvent.self, from: JSONSerialization.data(withJSONObject: json))
    }
    @Test func anotherClientsQueueConfigurationAndDirectoryUpdateTheSession() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("follow_ups.changed", ["turnId": "", "followUps": [
            "count": 1, "previews": ["Read the notes"], "admissionFailure": ["message": "attachment is unavailable"]]]))
        #expect(state.session.followUps?.count == 1)
        #expect(state.session.followUps?.previews == ["Read the notes"])
        #expect(state.session.followUps?.admissionFailure == "attachment is unavailable")
        try state.apply(event("follow_ups.changed", ["turnId": "", "followUps": ["count": 0]]))
        #expect(state.session.followUps?.count == 0)
        #expect(state.session.followUps?.admissionFailure == nil)

        try state.apply(event("session.configuration.changed", ["turnId": "", "configuration": [
            "model": "openai/gpt-5", "thinkingLevel": "low", "inputs": ["text", "image"], "configurationRevision": 2]]))
        #expect(state.session.model == "openai/gpt-5")
        #expect(state.session.thinking == "low")
        #expect(state.session.inputs == ["text", "image"])
        #expect(state.session.configurationRevision == 2)
        // A configuration older than the one shown changes nothing.
        try state.apply(event("session.configuration.changed", ["turnId": "", "configuration": [
            "model": "m", "thinkingLevel": "high", "configurationRevision": 1]]))
        #expect(state.session.model == "openai/gpt-5")

        let limits: [String: Any] = ["maxPathBytes": 4096, "maxPathComponents": 64, "defaultDirectoryPageSize": 100,
            "maxDirectoryPageSize": 200, "maxDirectoryEntries": 10000, "maxDirectoryResponseBytes": 524288,
            "maxDirectoryObservationBytes": 8388608, "maxPreviewBytes": 1000000, "maxPreviewLines": 5000,
            "maxActiveRequests": 1, "maxPendingRequests": 0]
        try state.apply(event("session.cwd.changed", ["turnId": "", "workspace": [
            "sessionId": "s", "cwd": "/repo/app", "workspaceId": "workspace_app", "state": "ready", "limits": limits]]))
        #expect(state.session.cwd == "/repo/app")
        #expect(state.session.workspace == "app")

        // These changes belong to the session, never to a turn.
        #expect(throws: ClientError.self) { try state.apply(event("follow_ups.changed", ["followUps": ["count": 0]])) }
        #expect(throws: ClientError.self) { try state.apply(event("follow_ups.changed", ["turnId": "", "followUps": [
            "count": 0, "admissionFailure": ["message": "nothing is queued"]]])) }
    }

    @MainActor @Test func aSessionCompactionIsSessionWorkThatItsRequesterReports() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("compaction.started", ["turnId": "", "compactionId": "compact_other"]))
        #expect(state.session.activity == "Compacting session…")
        try state.apply(event("compaction.completed", ["turnId": "", "compactionId": "compact_other", "compactionFailureReason": "canceled"]))
        #expect(state.session.activity == nil)
        #expect(state.session.compactionOutcome == CompactionOutcome(id: "compact_other", failed: true,
                                                                     detail: "Compaction was canceled before it finished.", automatic: false))
        // The client that asked for it, or for the model change that needed
        // it, reports how it ended.
        let feedback = SessionFeedback()
        feedback.observe(state.session)
        #expect(feedback.notices.isEmpty)
    }

    @Test func pluginDialogsSurviveModelRunBoundariesAndAreAnswerableWhileIdle() throws {
        var state = try SessionEventProjection(snapshot())
        let request: [String: Any] = ["id": "interaction_plugin", "sessionId": "s", "plugin": ["pluginId": "demo", "instance": "host:1"],
            "kind": "input", "title": "Plugin note", "initialValue": "hello", "createdAt": "2026-09-21T00:00:00Z"]
        try state.apply(event("interaction.requested", ["turnId": "", "interaction": request]))
        #expect(state.session.pendingInteractions?.map(\.id) == ["interaction_plugin"])
        #expect(state.session.tabStatus == .awaitingResponse)
        try state.apply(event("turn.started"))
        #expect(state.session.pendingInteractions?.map(\.id) == ["interaction_plugin"])
        try state.apply(event("turn.completed"))
        #expect(state.session.pendingInteractions?.map(\.id) == ["interaction_plugin"])
        #expect(state.session.tabStatus == .awaitingResponse)
        try state.apply(event("interaction.resolved", ["turnId": "", "interactionId": "interaction_plugin"]))
        #expect(state.session.pendingInteractions?.count == 0)
        #expect(state.session.tabStatus == .idle)
    }

    @Test func livePluginMessageAppearsOnceAndDefersToThePersistedRow() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("turn.started", ["status": "running"]))
        let added = try event("plugin.message.added", ["pluginId": "autoresearch", "text": "Continue the autoresearch loop."])
        try state.apply(added)
        try state.apply(added)
        #expect(state.session.messages.map(\.id) == ["live-plugin-t"])
        #expect(state.session.messages.map(\.role) == ["plugin"])
        #expect(state.session.messages.first?.text == "Continue the autoresearch loop.")
        #expect(state.session.messages.first?.plugin == PluginMessageOrigin(pluginID: "autoresearch", turnID: "t"))
        #expect(throws: ClientError.self) { try state.apply(event("plugin.message.added", ["text": "Unattributed"])) }

        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as? [String: Any])
        json["activeTurnId"] = "t"
        json["messages"] = [["id": "pluginmsg_a", "turnId": "t", "sequence": 1, "role": "context", "createdAt": "",
                             "boundaryId": "pluginmsg_a", "boundaryKind": "plugin_message", "boundarySource": "autoresearch",
                             "details": ["version": 1, "pluginId": "autoresearch"],
                             "content": [["kind": "text", "text": "Continue the autoresearch loop."]]]]
        var refreshed = try SessionEventProjection(JSONDecoder().decode(WireSessionSnapshot.self,
            from: JSONSerialization.data(withJSONObject: json)))
        try refreshed.apply(added)
        #expect(refreshed.session.messages.map(\.id) == ["pluginmsg_a"])
        #expect(refreshed.session.messages.first?.plugin == PluginMessageOrigin(pluginID: "autoresearch", turnID: "t"))
    }

    @Test func boundaryRecordsAreRowsFromCreationAndKeepTheirRowWhenTheyJoinATurn() throws {
        let cwdDetails: [String: Any] = ["version": 1, "previousCwd": "/repo", "cwd": "/repo/app"]
        let bashDetails: [String: Any] = ["version": 1, "command": "ls", "status": "completed", "exitCode": 0,
                                          "startedAt": "2026-01-01T00:00:00Z", "completedAt": "2026-01-01T00:00:01Z"]
        func record(_ id: String, kind: String, source: String, text: String, details: [String: Any]) -> [String: Any] {
            ["id": id, "turnId": "", "sequence": 0, "role": "context", "createdAt": "2026-01-01T00:00:01Z",
             "boundaryId": id, "boundaryKind": kind, "boundarySource": source, "details": details,
             "content": [["kind": "text", "text": "[\(kind) from \(source)]"], ["kind": "text", "text": text]]]
        }
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as? [String: Any])
        json["messages"] = [
            ["id": "message_user", "turnId": "turn_1", "sequence": 4, "role": "user", "createdAt": "",
             "content": [["kind": "text", "text": "Hello"]]],
            record("bash_1", kind: "bash", source: "composer", text: "[bash command: ls]\nREADME.md", details: bashDetails),
        ]
        let initial = try JSONDecoder().decode(WireSessionSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        var state = try SessionEventProjection(initial)
        #expect(state.session.messages.map(\.id) == ["message_user", "bash_1"])
        #expect(state.session.messages.map(\.role) == ["user", "bash"])
        #expect(state.session.messages.last?.bash?.command == "ls")
        #expect(state.session.messages.last?.bash?.output == "README.md")
        #expect(state.session.observedTurns == ["turn_1"])
        #expect(state.session.historyStart == 4)

        let created = try event("boundary.created", [
            "turnId": "", "boundaryId": "cwd:mutation_1", "boundaryKind": "cwd", "boundarySource": "user",
            "createdAt": "2026-01-01T00:00:02Z", "details": cwdDetails,
            "content": [["kind": "text", "text": "[cwd from user]"], ["kind": "text", "text": "The user changed directory."]],
        ])
        try state.apply(created)
        try state.apply(created)
        #expect(state.session.messages.map(\.id) == ["message_user", "bash_1", "cwd:mutation_1"])
        #expect(state.session.messages.last?.marker == .workingDirectory(path: "/repo/app", previous: "/repo"))

        // The same record, once it joins a completed turn under a history ID,
        // keeps its row.
        json["messages"] = [
            ["id": "message_user", "turnId": "turn_1", "sequence": 4, "role": "user", "createdAt": "",
             "content": [["kind": "text", "text": "Hello"]]],
            ["id": "message_cwd", "turnId": "turn_2", "sequence": 5, "role": "context", "createdAt": "",
             "boundaryId": "cwd:mutation_1", "boundaryKind": "cwd", "boundarySource": "user", "details": cwdDetails,
             "content": [["kind": "text", "text": "[cwd from user]"], ["kind": "text", "text": "The user changed directory."]]],
        ]
        let joined = try SessionProjection.snapshot(JSONDecoder().decode(WireSessionSnapshot.self,
            from: JSONSerialization.data(withJSONObject: json)))
        #expect(joined.messages.map(\.id) == ["message_user", "cwd:mutation_1"])
        #expect(joined.messages.last?.marker == .workingDirectory(path: "/repo/app", previous: "/repo"))
    }

    @Test func peerMessageEventAddsItsCardOnce() throws {
        var state = try SessionEventProjection(snapshot())
        let sender = "session_" + String(repeating: "c", count: 32)
        let created = try event("boundary.created", [
            "turnId": "t", "boundaryId": "peermsg_1", "boundaryKind": "peer_message", "boundarySource": sender,
            "createdAt": "2026-01-01T00:00:01Z",
            "details": ["version": 1, "messageId": "peermsg_1", "senderSessionId": sender, "senderName": "Coordinator",
                        "text": "Run the tests."],
            "content": [["kind": "text", "text": "[peer_message from \(sender)]"],
                        ["kind": "text", "text": "Message peermsg_1 from session \"Coordinator\" (\(sender)):\nRun the tests."]],
        ])
        try state.apply(created)
        try state.apply(created)
        #expect(state.session.messages.map(\.id) == ["peermsg_1"])
        #expect(state.session.messages.map(\.peer) == [PeerMessage(senderSessionID: sender, senderName: "Coordinator", text: "Run the tests.")])
    }

    @Test func resourceUpdateEventsShowOneMarkerThatRevisionsReplace() throws {
        var state = try SessionEventProjection(snapshot())
        func created(_ uris: [String]) throws -> WireSessionEvent {
            try event("boundary.created", [
                "turnId": "", "boundaryId": "mcpupdate_1", "boundaryKind": "mcp_resource_updated", "boundarySource": "filesystem",
                "createdAt": "2026-01-01T00:00:01Z",
                "details": ["version": 1, "server": "filesystem", "uris": uris],
                "content": [["kind": "text", "text": "[mcp_resource_updated from filesystem]"]],
            ])
        }
        try state.apply(created(["file:///a.md"]))
        try state.apply(created(["file:///a.md", "file:///b.md"]))
        #expect(state.session.messages.map(\.id) == ["mcpupdate_1"])
        #expect(state.session.messages.map(\.marker) == [.resourcesUpdated(server: "filesystem", uris: ["file:///a.md", "file:///b.md"], more: 0)])
    }

    @Test func bashBoundaryEventShowsTheSettledCommandInPlaceOfItsRunningRow() throws {
        var state = try SessionEventProjection(session: SessionExcerpt(id: "s", title: "Test", sourceTitle: "Kit server", model: "m",
            thinking: "off", workspace: "tmp", date: "", messages: [
                TranscriptMessage(id: "bash_1", role: "bash", text: "", tools: []),
            ]), source: [])
        try state.apply(event("boundary.created", [
            "turnId": "", "boundaryId": "bash_1", "boundaryKind": "bash", "boundarySource": "composer",
            "createdAt": "2026-01-01T00:00:01Z",
            "details": ["version": 1, "command": "ls", "status": "completed", "exitCode": 0,
                        "startedAt": "2026-01-01T00:00:00Z", "completedAt": "2026-01-01T00:00:01Z"],
            "content": [["kind": "text", "text": "[bash from composer]"], ["kind": "text", "text": "[bash command: ls]\nREADME.md"]],
        ]))
        #expect(state.session.messages.map(\.id) == ["bash_1"])
        #expect(state.session.messages.first?.bash?.status == "completed")
        #expect(state.session.messages.first?.bash?.output == "README.md")
        #expect(throws: ClientError.self) { try state.apply(event("boundary.created", ["turnId": "", "boundaryKind": "cwd"])) }
    }

    @Test func cumulativeUsageReplacesTotalsWithoutDependingOnLoadedMessages() throws {
        var state = try SessionEventProjection(snapshot())
        #expect(state.session.usage?.formattedCost == "$0.00")
        let usage: [String: Any] = ["input": 1200, "output": 340, "cacheRead": 5000,
            "cacheWrite": 20, "reasoning": 100, "totalTokens": 6560,
            "cost": ["input": 0.001, "output": 0.002, "cacheRead": 0.001, "cacheWrite": 0.0001, "total": 0.0041]]
        let update = try event("usage.changed", ["usage": usage])
        try state.apply(update)
        try state.apply(update)
        let totals = try #require(state.session.usage)
        #expect(totals.rows.map { $0.1 } == ["1,200", "340", "5,000", "20", "100", "6,560", "$0.004100"])
        #expect(totals.total == 6560)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as? [String: Any])
        json["usage"] = usage
        let refreshed = try SessionProjection.snapshot(JSONDecoder().decode(WireSessionSnapshot.self,
            from: JSONSerialization.data(withJSONObject: json)))
        #expect(refreshed.usage?.total == totals.total)
        #expect(refreshed.usage?.formattedCost == totals.formattedCost)
    }

    @Test func compactionProgressUsesSnapshotAndMatchingEvents() throws {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as? [String: Any])
        json["activeCompaction"] = ["id": "compact_a", "turnId": "t"]
        json["activeTurnId"] = "t"
        let initial = try JSONDecoder().decode(WireSessionSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        var state = try SessionEventProjection(initial)
        #expect(state.session.activeCompactionID == "compact_a")
        #expect(state.session.activity == "Compacting session…")
        try state.apply(event("compaction.completed", ["compactionId": "older"]))
        #expect(state.session.activeCompactionID == "compact_a")
        try state.apply(event("compaction.completed", ["compactionId": "compact_a"]))
        #expect(state.session.activeCompactionID == nil)
        #expect(state.session.compactionOutcome?.id == "compact_a")
        #expect(state.session.compactionOutcome?.failed == false)
        #expect(state.session.activity == "Working…")
    }

    @MainActor @Test func aFailedAutoCompactionExplainsItsReason() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("compaction.started", ["compactionId": "compact_a"]))
        try state.apply(event("compaction.completed", ["compactionId": "compact_a", "compactionFailureReason": "summary_truncated"]))
        #expect(state.session.compactionOutcome == CompactionOutcome(
            id: "compact_a", failed: true, detail: "The summary was longer than the compaction model's output limit."))
        let feedback = SessionFeedback()
        feedback.observe(state.session)
        #expect(feedback.notices.map(\.title) == ["Auto-compaction failed"])
        #expect(feedback.notices.first?.detail == "The summary was longer than the compaction model's output limit.")

        // A reason this app doesn't know is refused, never shown as text.
        #expect(throws: (any Error).self) {
            try event("compaction.completed", ["compactionId": "compact_b", "compactionFailureReason": "disk_full"])
        }
    }

    @Test func aTurnThatCompactionFailedSaysWhy() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("turn.started"))
        try state.apply(event("turn.completed", ["status": "failed", "errorMessage": "Context compaction failed",
                                                 "compactionFailureReason": "not_adaptable"]))
        let text = "Context compaction failed. The conversation can't be reduced to fit the model's context."
        #expect(state.session.messages.last?.marker == .turnEnded(.failed, message: text))
        // The row survives a refresh whose snapshot holds no reason.
        let refreshed = try SessionEventProjection(snapshot(), turnEnd: state.turnEnd)
        #expect(refreshed.session.messages.last?.marker == .turnEnded(.failed, message: text))
    }

    @Test func contextTracksSnapshotUpdatesAndCompaction() throws {
        let data = try JSONEncoder().encode(snapshot())
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["contextTokens"] = 82_000
        json["contextWindow"] = 200_000
        let initial = try JSONDecoder().decode(WireSessionSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        var state = try SessionEventProjection(initial)
        #expect(state.session.contextTokens == 82_000)
        #expect(state.session.contextWindow == 200_000)
        try state.apply(event("context.changed", ["contextTokens": 180_000, "contextWindow": 200_000]))
        #expect(SessionContext(tokens: state.session.contextTokens, capacity: state.session.contextWindow)?.percentage == 90)
        try state.apply(event("context.changed", ["contextTokens": 20_000, "contextWindow": 100_000]))
        #expect(SessionContext(tokens: state.session.contextTokens, capacity: state.session.contextWindow)?.percentage == 20)
    }

    @Test func liveImageResultsRetainAttachmentIdentityAndTruncation() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("turn.started"))
        try state.apply(event("tool.output.delta", ["toolCallId": "image", "toolName": "show_image",
            "contentTruncated": true, "content": [["kind": "image", "filename": "live.png",
                "mediaType": "image/png", "attachmentId": "attachment_live"]]]))
        let tool = try #require(state.session.messages.last?.tools.first)
        #expect(tool.attachments?.first?.id == "attachment_live")
        #expect(tool.contentTruncated == true)
    }

    @Test func aStoredUserMessageTakesItsLiveRowsPlaceOnce() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("turn.started"))
        try state.apply(event("user.message.added", ["text": "Attachment"]))
        try state.apply(event("assistant.started", ["messageId": "a"]))
        try state.apply(event("assistant.completed", ["messageId": "a", "text": "Looking"]))
        let stored: [String: Any] = ["id": "message_0123456789abcdef0123456789abcdef",
            "turnId": "t", "sequence": 1, "role": "user", "createdAt": "2026-11-05T00:00:00Z",
            "content": [["kind": "image", "filename": "shot.png", "mediaType": "image/png", "attachmentId": "attachment_shot"]]]
        let message = try JSONDecoder().decode(WireTranscriptMessage.self, from: JSONSerialization.data(withJSONObject: stored))
        let otherTurn = state.acceptUserMessage(message, turn: "other")
        #expect(!otherTurn)
        let accepted = state.acceptUserMessage(message, turn: "t")
        #expect(accepted)
        // In its place, with what follows it where it was.
        #expect(state.session.messages.map(\.id) == ["message_0123456789abcdef0123456789abcdef", "a"])
        #expect(state.session.messages.first?.text == "")
        #expect(state.session.messages.first?.attachments?.map(\.filename) == ["shot.png"])
        // Its live row is gone, so the same message again changes nothing.
        let again = state.acceptUserMessage(message, turn: "t")
        #expect(!again)
    }

    @Test func annotationOnlyLivePreviewWaitsForPersistedEvidence() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("turn.started"))
        try state.apply(event("user.message.added", ["text": "Annotations"]))
        #expect(state.session.observedTurns == ["t"])
        #expect(state.session.messages.map(\.text) == ["Annotations"])
        try state.apply(event("annotation.submitted", ["annotationIds": [5]]))
        #expect(state.session.messages.map(\.text) == ["Annotations"])

        let evidence: [String: Any] = ["kind": "annotations", "annotations": [[
            "originalAnnotationId": 5, "anchor": ["kind": "workspace_file", "workspaceFile": [
                "workspaceId": "workspace_test", "path": "README.md", "fileRevision": "file_test",
                "startLine": 7, "endLine": 7]], "body": "testing annotations",
            "preview": ["startLine": 7, "endLine": 7, "text": "Kit is implemented in Go."]]]]
        let canonical: [String: Any] = ["id": "message_0123456789abcdef0123456789abcdef",
            "turnId": "t", "sequence": 1, "role": "user", "createdAt": "2026-09-17T00:00:00Z",
            "content": [evidence]]
        let accepted = try JSONDecoder().decode(WireTranscriptMessage.self, from: JSONSerialization.data(withJSONObject: canonical))
        try state.acceptAnnotationMessage(accepted, ids: [5])
        #expect(state.session.messages.map(\.id) == ["message_0123456789abcdef0123456789abcdef"])
        #expect(state.session.messages.first?.annotations?.map(\.body) == ["testing annotations"])
        #expect(state.session.messages.first?.annotations?.map(\.source) == ["Kit is implemented in Go."])

        var withText = try SessionEventProjection(snapshot())
        try withText.apply(event("user.message.added", ["text": "Please review this"]))
        var textAndEvidence = canonical
        textAndEvidence["content"] = [["kind": "text", "text": "Please review this"], evidence]
        let acceptedWithText = try JSONDecoder().decode(WireTranscriptMessage.self,
            from: JSONSerialization.data(withJSONObject: textAndEvidence))
        try withText.acceptAnnotationMessage(acceptedWithText, ids: [5])
        #expect(withText.session.messages.map(\.text) == ["Please review this"])
        #expect(withText.session.messages.first?.annotations?.map(\.body) == ["testing annotations"])

        var failedLookup = try SessionEventProjection(snapshot())
        try failedLookup.apply(event("user.message.added", ["text": "Annotations"]))
        try failedLookup.apply(event("annotation.submitted", ["annotationIds": [5]]))
        failedLookup.discardAnnotationPreview()
        #expect(failedLookup.session.messages.isEmpty)

        var literal = try SessionEventProjection(snapshot())
        try literal.apply(event("user.message.added", ["text": "Annotations"]))
        try literal.apply(event("turn.completed"))
        literal.clearAnnotationPreviewCandidate()
        literal.discardAnnotationPreview()
        #expect(literal.session.messages.map(\.text) == ["Annotations"])
    }

    @Test func runIdentityRetryAndTerminalFailureAreProjected() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("turn.started"))
        #expect(state.session.activeRunID == "t")
        try state.apply(event("user.message.added", ["text": "Hello"]))
        #expect(state.session.observedTurns == ["t"])
        try state.apply(event("provider.retry.scheduled", ["providerRetry": ["count": 2, "retryAt": "2026-09-13T18:00:00Z"]]))
        #expect(state.session.providerRetryCount == 2)
        #expect(state.session.providerRetryAt == "2026-09-13T18:00:00Z")
        try state.apply(event("provider.retry.started"))
        #expect(state.session.providerRetryAt == nil)
        try state.apply(event("turn.completed", ["errorMessage": "Provider unavailable"]))
        #expect(state.session.activeRunID == nil)
        #expect(state.session.messages.last?.marker == .turnEnded(.failed, message: "Provider unavailable"))
    }

    @Test func aTurnThatEndsEarlyClosesWithOneRowThatSurvivesARefresh() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("turn.started"))
        try state.apply(event("user.message.added", ["text": "Hello"]))
        let failed = try event("turn.completed", ["status": "failed", "errorMessage": "Provider unavailable"])
        try state.apply(failed)
        try state.apply(failed)
        #expect(state.session.messages.filter { $0.marker != nil }.map(\.id) == ["turn-end:t"])
        #expect(state.session.messages.last?.marker == .turnEnded(.failed, message: "Provider unavailable"))
        // The stored snapshot may hold no reason for a turn that failed early.
        let refreshed = try SessionEventProjection(snapshot(), turnEnd: state.turnEnd)
        #expect(refreshed.session.messages.last?.marker == .turnEnded(.failed, message: "Provider unavailable"))
        // The row stays carried across later refreshes until another turn starts.
        var again = try SessionEventProjection(snapshot(), turnEnd: refreshed.turnEnd)
        #expect(again.session.messages.map(\.id) == ["turn-end:t"])
        try again.apply(event("turn.started", ["turnId": "next"]))
        #expect(again.turnEnd == nil)

        var stopped = try SessionEventProjection(snapshot())
        try stopped.apply(event("turn.completed", ["turnId": "u", "status": "aborted", "errorMessage": "Stopped by user"]))
        try stopped.apply(event("turn.completed", ["turnId": "v", "status": "interrupted", "errorMessage": "Server restarted"]))
        try stopped.apply(event("turn.completed", ["turnId": "w", "status": "completed"]))
        #expect(stopped.session.messages.compactMap(\.marker) == [
            .turnEnded(.stopped, message: "Stopped by user"), .turnEnded(.interrupted, message: "Server restarted"),
        ])
    }

    @Test func renameUpdatesTitleWithoutChangingIdentity() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("session.name.changed", ["sessionName": "New title"]))
        #expect(state.session.id == "s")
        #expect(state.session.title == "New title")
    }

    @Test func toolsAppearAndUpdateBeforeTurnFinishes() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("tool.planned", ["toolCallId": "a", "toolName": "bash", "arguments": "{}", "messageId": "m"]))
        #expect(state.session.messages[0].tools[0].status == "Planned")
        try state.apply(event("tool.started", ["toolCallId": "a", "toolName": "bash"]))
        #expect(state.session.messages[0].tools[0].status == "Running…")
        for value in ["first", " second"] {
            try state.apply(event("tool.output.delta", ["toolCallId": "a", "toolName": "bash", "content": [["kind": "text", "text": value]]]))
        }
        #expect(state.session.messages[0].tools[0].output == "first second")
        try state.apply(event("tool.completed", ["toolCallId": "a", "toolName": "bash", "content": [["kind": "text", "text": "Final"]], "isError": true]))
        try state.apply(event("tool.started", ["toolCallId": "b", "toolName": "read"]))
        #expect(state.session.messages.count == 1)
        #expect(state.session.messages[0].tools.map(\.id) == ["a", "b"])
        #expect(state.session.messages[0].tools[0].output == "Final")
        #expect(state.session.messages[0].tools[0].failed)
        #expect(state.session.messages[0].tools[0].arguments == "{}")
    }
    @Test func liveToolsAreTimedAndSettleWhenTheTurnEnds() throws {
        var state = try SessionEventProjection(snapshot())
        let start = Date(timeIntervalSince1970: 100)
        try state.apply(event("tool.planned", ["toolCallId": "a", "toolName": "bash", "messageId": "m"]), receivedAt: start)
        try state.apply(event("tool.planned", ["toolCallId": "b", "toolName": "read", "messageId": "m"]), receivedAt: start)
        try state.apply(event("tool.planned", ["toolCallId": "c", "toolName": "bash", "messageId": "m"]), receivedAt: start)
        #expect(state.session.messages[0].tools[0].startedAt == nil)
        try state.apply(event("tool.started", ["toolCallId": "a", "toolName": "bash"]), receivedAt: start.addingTimeInterval(1))
        try state.apply(event("tool.completed", ["toolCallId": "a", "toolName": "bash", "details": ["exitCode": 2]]),
                        receivedAt: start.addingTimeInterval(9))
        try state.apply(event("tool.started", ["toolCallId": "c", "toolName": "bash"]), receivedAt: start.addingTimeInterval(10))
        try state.apply(event("turn.completed"), receivedAt: start.addingTimeInterval(12))
        let tools = state.session.messages[0].tools
        #expect(tools[0].startedAt == start.addingTimeInterval(1))
        #expect(tools[0].finishedAt == start.addingTimeInterval(9))
        #expect(ToolPresentation(tools[0]).facts == [ToolFact(text: "exit 2", tone: .danger)])
        #expect(tools[1].notRun == true)
        #expect(tools[1].running == false)
        #expect(tools[2].status == "Completed")
        #expect(tools[2].finishedAt == start.addingTimeInterval(12))
    }
    @Test func unfinishedSnapshotToolCallReceivesLiveUpdatesInPlace() throws {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as! [String: Any]
        json["activeTurnId"] = "t"
        json["messages"] = [
            ["id": "question", "turnId": "t", "sequence": 1, "role": "user", "createdAt": "",
             "content": [["kind": "text", "text": "Read it"]]],
            ["id": "assistant", "turnId": "t", "sequence": 2, "role": "assistant", "createdAt": "", "stopReason": "toolUse",
             "content": [["kind": "toolCall", "toolCallId": "a", "toolName": "read"]]]
        ]
        var state = try SessionEventProjection(JSONDecoder().decode(WireSessionSnapshot.self, from: JSONSerialization.data(withJSONObject: json)))
        try state.apply(event("tool.completed", ["toolCallId": "a", "toolName": "read", "content": [["kind": "text", "text": "Contents"]]]))
        #expect(state.session.messages.map(\.id) == ["question", "tools-a"])
        #expect(state.session.messages[1].tools.map(\.id) == ["a"])
        #expect(state.session.messages[1].tools[0].status == "Completed")
        #expect(state.session.messages[1].tools[0].output == "Contents")
    }

    @Test func onlyToolCompletionsReceivedLiveAreMarkedAndCarriedAcrossRefresh() throws {
        var state = try SessionEventProjection(snapshot())
        let details: [String: Any] = ["presentation": "open-url", "url": "https://example.com/"]
        try state.apply(event("tool.completed", ["toolCallId": "replayed", "toolName": "open_url", "details": details]))
        try state.apply(event("tool.completed", ["toolCallId": "live", "toolName": "open_url", "details": details]),
                        receivedAt: Date(timeIntervalSince1970: 100))
        #expect(state.session.messages[0].tools.map(\.id) == ["replayed", "live"])
        #expect(state.session.messages[0].tools.map(\.completedLive) == [nil, true])
        #expect(state.liveCompletions == ["live"])

        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as! [String: Any]
        json["messages"] = [
            ["id": "assistant", "turnId": "t", "sequence": 1, "role": "assistant", "createdAt": "", "stopReason": "toolUse",
             "content": [["kind": "toolCall", "toolCallId": "replayed", "toolName": "open_url"],
                         ["kind": "toolCall", "toolCallId": "live", "toolName": "open_url"]]],
            ["id": "r1", "turnId": "t", "sequence": 2, "role": "tool", "createdAt": "", "toolCallId": "replayed",
             "toolName": "open_url", "content": [["kind": "text", "text": "true"]], "details": details],
            ["id": "r2", "turnId": "t", "sequence": 3, "role": "tool", "createdAt": "", "toolCallId": "live",
             "toolName": "open_url", "content": [["kind": "text", "text": "true"]], "details": details]
        ]
        let refreshed = try SessionEventProjection(
            JSONDecoder().decode(WireSessionSnapshot.self, from: JSONSerialization.data(withJSONObject: json)),
            liveCompletions: state.liveCompletions)
        #expect(refreshed.session.messages.flatMap(\.tools).map(\.id) == ["replayed", "live"])
        #expect(refreshed.session.messages.flatMap(\.tools).map(\.completedLive) == [nil, true])
        #expect(refreshed.liveCompletions == ["live"])
    }

    private func pageRequest(_ sequence: Int64, url: String?) throws -> WireSessionEvent {
        var json: [String: Any] = ["streamId": "stream", "sequence": sequence, "sessionId": "s", "kind": "url.open.requested"]
        if let url { json["url"] = url }
        return try JSONDecoder().decode(WireSessionEvent.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func onlyPageRequestsReceivedLiveWithAWebAddressAreKeptAndCarriedAcrossRefresh() throws {
        var state = try SessionEventProjection(snapshot())
        let now = Date(timeIntervalSince1970: 100)
        try state.apply(pageRequest(1, url: "https://example.com/replayed"))
        try state.apply(pageRequest(2, url: nil), receivedAt: now)
        try state.apply(pageRequest(3, url: "file:///etc/passwd"), receivedAt: now)
        try state.apply(pageRequest(4, url: "https://example.com/live"), receivedAt: now)
        try state.apply(pageRequest(5, url: "http://localhost:3000/"), receivedAt: now)
        let live = [RequestedPage(id: "stream:4", url: URL(string: "https://example.com/live")!),
                    RequestedPage(id: "stream:5", url: URL(string: "http://localhost:3000/")!)]
        #expect(state.session.requestedPages == live)
        #expect(state.session.messages.isEmpty)
        #expect(throws: ClientError.self) {
            try state.apply(event("url.open.requested", ["url": "https://example.com/turn"]), receivedAt: now)
        }

        let refreshed = try SessionEventProjection(snapshot(), requestedPages: state.session.requestedPages)
        #expect(refreshed.session.requestedPages == live)
        #expect(try SessionEventProjection(snapshot()).session.requestedPages == nil)
    }

    @Test func keepsOnlyTheMostRecentLivePageRequests() throws {
        var state = try SessionEventProjection(snapshot())
        let limit = SessionEventProjection.requestedPageLimit
        for sequence in 1...Int64(limit + 2) {
            try state.apply(pageRequest(sequence, url: "https://example.com/\(sequence)"), receivedAt: Date())
        }
        #expect(state.session.requestedPages?.map(\.id) == (3...(limit + 2)).map { "stream:\($0)" })
    }

    @Test func toolUpdatesFollowRowsAfterEarlierRowsAreRemoved() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("user.message.added", ["text": "Annotations"]))
        try state.apply(event("tool.started", ["toolCallId": "a", "toolName": "read"]))
        #expect(state.session.messages.map(\.id) == ["live-user-t", "tools-a"])
        state.discardAnnotationPreview()
        try state.apply(event("tool.completed", ["toolCallId": "a", "toolName": "read", "content": [["kind": "text", "text": "Done"]]]))
        #expect(state.session.messages.map(\.id) == ["tools-a"])
        #expect(state.session.messages[0].tools.map(\.status) == ["Completed"])
        #expect(state.session.messages[0].tools.map(\.output) == ["Done"])
    }

    private func limited(_ limit: Int) throws -> SessionEventProjection {
        try SessionEventProjection(session: SessionProjection.snapshot(snapshot()), source: [], retainedLiveLimit: limit)
    }

    @Test func releasedLiveContentDoesNotCountTowardTheLimit() throws {
        var state = try limited(1024)
        try state.apply(event("turn.started"))
        let chunk = String(repeating: "x", count: 800)
        for index in 0..<8 {
            let message = "m\(index)", tool = "tool\(index)"
            try state.apply(event("assistant.started", ["messageId": message]))
            try state.apply(event("assistant.text.delta", ["messageId": message, "delta": chunk, "contentIndex": 0]))
            try state.apply(event("assistant.completed", ["messageId": message, "text": "Reply \(index)"]))
            try state.apply(event("tool.output.delta", ["toolCallId": tool, "toolName": "bash", "content": [["kind": "text", "text": chunk]]]))
            try state.apply(event("tool.completed", ["toolCallId": tool, "toolName": "bash", "content": [["kind": "text", "text": "done"]]]))
        }
        #expect(state.liveContentSuspended == false)
        #expect(state.session.messages.filter { $0.role == "assistant" }.map(\.text) == (0..<8).map { "Reply \($0)" })
        #expect(state.session.messages.flatMap(\.tools).map(\.output) == Array(repeating: "done", count: 8))
        try state.apply(event("assistant.started", ["messageId": "streaming"]))
        try state.apply(event("assistant.thinking.delta", ["messageId": "streaming", "delta": "Still streaming", "contentIndex": 0]))
        #expect(state.session.activity == "Still streaming")
    }

    @Test func liveContentAboveTheLimitIsSuspendedUntilTheNextTurn() throws {
        var state = try limited(1024)
        try state.apply(event("turn.started"))
        let chunk = String(repeating: "x", count: 600)
        try state.apply(event("assistant.started", ["messageId": "m"]))
        try state.apply(event("assistant.thinking.delta", ["messageId": "m", "delta": "Planning", "contentIndex": 0]))
        try state.apply(event("assistant.text.delta", ["messageId": "m", "delta": chunk, "contentIndex": 1]))
        try state.apply(event("tool.output.delta", ["messageId": "m", "toolCallId": "a", "toolName": "bash", "content": [["kind": "text", "text": chunk]]]))
        #expect(state.liveContentSuspended)
        #expect(state.session.activity == "Working…")

        // Suspended deltas neither accumulate nor end the stream.
        try state.apply(event("tool.output.delta", ["toolCallId": "a", "toolName": "bash", "content": [["kind": "text", "text": chunk]]]))
        try state.apply(event("assistant.thinking.delta", ["messageId": "m", "delta": " more", "contentIndex": 0]))
        #expect(state.session.messages.flatMap(\.tools).map(\.output.count) == [600])
        #expect(state.session.activity == "Working…")
        try state.apply(event("tool.completed", ["toolCallId": "a", "toolName": "bash", "content": [["kind": "text", "text": "Final"]]]))
        try state.apply(event("assistant.completed", ["messageId": "m", "text": "Answer"]))
        #expect(state.session.messages.map(\.role) == ["tools", "assistant"])
        #expect(state.session.messages.flatMap(\.tools).map(\.status) == ["Completed"])
        #expect(state.session.messages.flatMap(\.tools).map(\.output) == ["Final"])
        #expect(state.session.messages.last?.text == "Answer")

        try state.apply(event("turn.completed", ["status": "completed"]))
        try state.apply(event("turn.started", ["turnId": "t2"]))
        #expect(state.liveContentSuspended == false)
        try state.apply(event("assistant.started", ["turnId": "t2", "messageId": "n"]))
        try state.apply(event("assistant.thinking.delta", ["turnId": "t2", "messageId": "n", "delta": "Next turn", "contentIndex": 0]))
        #expect(state.session.activity == "Next turn")
    }

    @Test func onlyAnAssistantStartedAfterAKnownBoundaryProducesADraft() throws {
        func message(_ kind: String, _ sequence: Int, _ id: String) throws -> WireSessionEvent {
            try event(kind, ["sequence": sequence, "messageId": id, "delta": "A fresh phrase.", "contentIndex": 0])
        }
        let replayed = try message("assistant.started", 4, "old")
        let oldDelta = try message("assistant.text.delta", 6, "old")
        let started = try message("assistant.started", 7, "new")
        let delta = try message("assistant.text.delta", 8, "new")
        let complete = try message("assistant.completed", 9, "new")
        var eligibility = AssistantDraftEligibility()
        eligibility.apply(started, after: nil)
        eligibility.apply(delta, after: nil)
        #expect(eligibility.draftID == nil)
        eligibility.apply(replayed, after: 5)
        eligibility.apply(oldDelta, after: 5)
        #expect(eligibility.draftID == nil)

        var rotated = AssistantDraftEligibility()
        rotated.apply(replayed, after: 5, newTurnReplay: true)
        rotated.apply(try message("assistant.text.delta", 5, "old"), after: 5, newTurnReplay: true)
        #expect(rotated.draftID == nil)
        rotated.apply(oldDelta, after: 5, newTurnReplay: true)
        #expect(rotated.draftID == "old")

        var projection = try SessionEventProjection(snapshot())
        for event in [started, delta, complete] {
            try projection.apply(event)
            eligibility.apply(event, after: 5)
            if event.sequence == 8 {
                #expect(eligibility.draftID.flatMap { projection.assistantDraft(for: $0) } ==
                    AssistantDraft(id: "new", text: "A fresh phrase."))
                #expect(projection.session.messages.isEmpty)
            }
        }
        #expect(eligibility.draftID == nil)
        #expect(projection.session.messages.map(\.text) == ["A fresh phrase."])
    }

    @MainActor @Test func progressBetweenToolsStartsOnTheFirstReadableDelivery() throws {
        var state = try SessionEventProjection(snapshot())
        var eligibility = AssistantDraftEligibility()
        let draft = PacedAssistantDraft()
        let events = [
            try event("tool.planned", ["sequence": 1, "toolCallId": "a", "toolName": "read"]),
            try event("assistant.started", ["sequence": 2, "messageId": "progress"]),
            try event("assistant.text.delta", ["sequence": 3, "messageId": "progress", "delta": "Check", "contentIndex": 0]),
            try event("assistant.text.delta", ["sequence": 4, "messageId": "progress", "delta": "ing the next file now.", "contentIndex": 0]),
            try event("assistant.completed", ["sequence": 5, "messageId": "progress", "text": "Checking the next **file** now."]),
            try event("tool.planned", ["sequence": 6, "toolCallId": "b", "toolName": "read"]),
        ]
        for item in events {
            try state.apply(item)
            eligibility.apply(item, after: 0)
            draft.receive(eligibility.draftID.flatMap { state.assistantDraft(for: $0) }, generation: "a")
            if item.sequence == 3 { #expect(draft.id == nil) }
            if item.sequence == 4 {
                #expect(draft.id == "progress")
                #expect(draft.stream.document.preview.blocks == [.paragraph(AttributedString("Checking"))])
            }
        }
        #expect(draft.stream.document.preview.blocks.isEmpty)
        #expect(state.session.messages.map(\.role) == ["tools", "assistant", "tools"])
        #expect(state.session.messages[1].text == "Checking the next **file** now.")
    }

    @Test func thinkingStreamsButProseAppearsAtomically() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("assistant.started", ["messageId": "m"]))
        try state.apply(event("assistant.thinking.delta", ["messageId": "m", "delta": "Inspecting files", "contentIndex": 0]))
        #expect(state.session.activity == "Inspecting files")
        try state.apply(event("assistant.text.delta", ["messageId": "m", "delta": "Hello", "contentIndex": 1]))
        #expect(state.session.messages.count == 0)
        try state.apply(event("assistant.completed", ["messageId": "m", "text": "Hello world"]))
        #expect(state.session.messages.map(\.text) == ["Hello world"])
        try state.apply(event("turn.completed", ["status": "completed"]))
        #expect(state.session.activity == nil)
    }
    @Test func activityCardShowsTheLatestThinkingLineUntilWorkResumes() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("turn.started"))
        try state.apply(event("assistant.started", ["messageId": "m"]))
        try state.apply(event("assistant.thinking.delta", ["messageId": "m", "delta": "The tree is split.\n\n", "contentIndex": 0]))
        try state.apply(event("assistant.thinking.delta", ["messageId": "m", "delta": "Checking `equalized()`", "contentIndex": 0]))
        #expect(state.session.activity == "Checking `equalized()`")
        try state.apply(event("tool.started", ["messageId": "m", "toolCallId": "a", "toolName": "bash"]))
        #expect(state.session.activity == "Working…")
        try state.apply(event("turn.completed", ["status": "completed"]))
        #expect(state.session.activity == nil)
    }
    @Test func repeatedLiveCompletionUpdatesResponseInPlace() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("assistant.completed", ["messageId": "m", "text": "First response"]))
        try state.apply(event("assistant.completed", ["messageId": "later", "text": "Later response"]))
        try state.apply(event("assistant.completed", ["messageId": "m", "text": "Final response"]))
        try state.apply(event("assistant.completed", ["messageId": "m", "text": "Final response"]))
        #expect(state.session.messages.map(\.id) == ["m", "later"])
        #expect(state.session.messages.map(\.text) == ["Final response", "Later response"])
    }

    @Test func replayKeepsPersistedCallsAndMessagesUnique() throws {
        let base = try snapshot()
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
        json["messages"] = [
            ["id": "assistant", "turnId": "t", "sequence": 1, "role": "assistant", "createdAt": "", "stopReason": "toolUse",
             "content": [["kind": "toolCall", "toolCallId": "a", "toolName": "read"]]],
            ["id": "result", "turnId": "t", "sequence": 2, "role": "tool", "createdAt": "", "toolCallId": "a",
             "content": [["kind": "text", "text": "Persisted result"]]]
        ]
        var state = try SessionEventProjection(JSONDecoder().decode(WireSessionSnapshot.self, from: JSONSerialization.data(withJSONObject: json)))
        try state.apply(event("tool.started", ["toolCallId": "a", "toolName": "read"]))
        try state.apply(event("tool.output.delta", ["toolCallId": "a", "toolName": "read", "content": [["kind": "text", "text": "Persisted result"]]]))
        #expect(state.session.messages.count == 1)
        #expect(state.session.messages[0].tools.map(\.output) == ["Persisted result"])
    }

    @Test func pendingSnapshotProseStaysBufferedOnResume() throws {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as! [String: Any]
        json["activeTurnId"] = "t"
        json["messages"] = [["id": "m", "turnId": "t", "sequence": 1, "role": "assistant", "createdAt": "",
                              "content": [["kind": "text", "text": "Hello"]]]]
        var state = try SessionEventProjection(JSONDecoder().decode(WireSessionSnapshot.self, from: JSONSerialization.data(withJSONObject: json)))
        #expect(state.session.messages.count == 0)
        try state.apply(event("assistant.text.delta", ["messageId": "m", "delta": " world", "contentIndex": 0]))
        try state.apply(event("assistant.completed", ["messageId": "m"]))
        #expect(state.session.messages.map(\.text) == ["Hello world"])
    }

    @Test func toolStreamRetainsThinkingEvidence() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("assistant.started", ["messageId": "m"]))
        try state.apply(event("assistant.thinking.delta", ["messageId": "m", "delta": "**Inspect** the files", "contentIndex": 0]))
        #expect(state.session.messages.count == 0)
        #expect(state.session.activity == "**Inspect** the files")
        try state.apply(event("tool.planned", ["messageId": "m", "toolCallId": "a", "toolName": "read"]))
        #expect(state.session.messages[0].tools[0].thinking == "**Inspect** the files")
        try state.apply(event("assistant.completed", ["messageId": "m", "thinking": "**Inspect** the files carefully"]))
        try state.apply(event("tool.started", ["toolCallId": "a", "toolName": "read"]))
        try state.apply(event("tool.started", ["toolCallId": "b", "toolName": "read"]))
        #expect(state.session.messages[0].tools.compactMap(\.thinking) == ["**Inspect** the files carefully"])
        try state.apply(event("turn.completed", ["status": "completed"]))
        #expect(state.session.messages[0].tools[0].thinking == "**Inspect** the files carefully")
    }

    @Test func tabStatusTracksRunAndMultiplePendingRequests() throws {
        var state = try SessionEventProjection(snapshot())
        #expect(state.session.tabStatus == .idle)
        try state.apply(event("turn.started"))
        #expect(state.session.tabStatus == .running)
        let request: [String: Any] = ["id": "one", "sessionId": "s", "turnId": "t", "toolCallId": "tool",
                                      "kind": "confirm", "title": "Continue?", "createdAt": ""]
        var second = request
        second["id"] = "two"
        try state.apply(event("interaction.requested", ["interaction": request]))
        try state.apply(event("interaction.requested", ["interaction": second]))
        try state.apply(event("interaction.requested", ["interaction": request]))
        #expect(state.session.tabStatus == .awaitingResponse)
        try state.apply(event("interaction.resolved", ["interactionId": "one"]))
        #expect(state.session.tabStatus == .awaitingResponse)
        try state.apply(event("interaction.resolved", ["interactionId": "two"]))
        #expect(state.session.tabStatus == .running)
        try state.apply(event("turn.completed", ["status": "completed"]))
        #expect(state.session.tabStatus == .idle)

        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as! [String: Any]
        json["activeTurnId"] = "t"
        json["pendingInteractions"] = [request]
        let resumed = try SessionEventProjection(JSONDecoder().decode(WireSessionSnapshot.self, from: JSONSerialization.data(withJSONObject: json)))
        #expect(resumed.session.tabStatus == .awaitingResponse)
    }

}
