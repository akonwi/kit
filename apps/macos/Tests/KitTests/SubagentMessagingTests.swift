import AppKit
import Foundation
import Testing
@testable import Kit

private let childID = "subagent_00000000000000000000000000000001"
private let taskID = "task_00000000000000000000000000000001"
private func receipt(agent: String = "helper", conversation: String? = nil) throws -> SubagentReceipt {
    let json = """
    {"conversation":{"id":"\(childID)","agentName":"helper","model":"provider/model","thinkingLevel":"medium","state":"running","generation":1,"queuedTasks":0,"updatedAt":"2026-09-15T00:00:00Z"},"task":{"id":"\(taskID)","sequence":1,"state":"running","cancellationGeneration":1,"queuedAt":"2026-09-15T00:00:00Z"}}
    """
    return try SubagentReceipt(JSONDecoder().decode(WireSubagentOperationResult.self, from: Data(json.utf8)), agent: agent, conversation: conversation)
}
private actor MessagingStub: SubagentMessagingClient {
    nonisolated let serverID = "test"
    nonisolated let isDemo = false
    let fail: Bool
    var selectors: [String?] = []
    init(fail: Bool = false) { self.fail = fail }
    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.disconnected }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
    func subagentTranscript(session: String, conversation: String) async throws -> [TranscriptMessage] { [] }
    func sendSubagent(_ session: String, agent: String, conversation: String?, message: String) async throws -> SubagentReceipt {
        selectors.append(conversation)
        if fail { throw ClientError.disconnected }
        return try receipt(agent: agent, conversation: conversation)
    }
}

@MainActor struct SubagentMessagingTests {
    @Test func startsThenFollowsUpInAcknowledgedConversation() async {
        let state = SubagentSendOperation(), client = MessagingStub()
        var refreshes = 0
        state.draft = "First task"
        await state.send(session: "s", agent: "helper", conversation: nil, client: client) { refreshes += 1 }
        #expect(state.conversationID == childID)
        #expect(state.draft == "")
        state.draft = "Follow up"
        await state.send(session: "s", agent: "helper", conversation: nil, client: client) { refreshes += 1 }
        #expect(await client.selectors == [nil, childID])
        #expect(refreshes == 2)
        #expect(state.pending == false)
    }
    @Test func lostAcknowledgementRefreshesWithoutReplayAndPreservesDraft() async {
        let state = SubagentSendOperation(), client = MessagingStub(fail: true)
        var refreshes = 0
        state.draft = "Keep this draft"
        await state.send(session: "s", agent: "helper", conversation: childID, client: client) { refreshes += 1 }
        #expect(state.draft == "Keep this draft")
        #expect(refreshes == 1)
        #expect(await client.selectors.count == 1)
        #expect(state.error != nil)
        #expect(state.pending == false)
    }
    @Test func refreshFailureDoesNotTurnAcknowledgedMessageIntoRetry() async {
        let state = SubagentSendOperation(), client = MessagingStub()
        state.draft = "Accepted"
        await state.send(session: "s", agent: "helper", conversation: nil, client: client) { throw ClientError.disconnected }
        #expect(state.draft == "")
        #expect(state.conversationID == childID)
        #expect(state.error != nil)
        #expect(await client.selectors.count == 1)
    }
    @Test func replyMustMatchAgentAndConversation() throws {
        #expect(throws: ClientError.self) { try receipt(agent: "different") }
        #expect(throws: ClientError.self) { try receipt(conversation: "subagent_00000000000000000000000000000002") }
    }
    @Test func subagentInputPreservesLiteralShellPrefixes() {
        let editor = ComposerTextView(frame: .zero)
        editor.shellEnabled = false
        editor.setDraftText("!!important instructions")
        #expect(editor.string == "!!important instructions")
        #expect(editor.draftText == "!!important instructions")
    }
}
