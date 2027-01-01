import AppKit
import SwiftUI
import Foundation
import Testing
@testable import Kit

private actor MutationStub: SessionMutationClient {
    nonisolated let serverID = "test"
    nonisolated let isDemo = false
    var snapshotFailure: ClientError?
    var durableMessages: [String: [TranscriptMessage]] = [:]
    var snapshotReads = 0
    func failSnapshots(_ error: ClientError?) { snapshotFailure = error }
    func acceptThenLoseAcknowledgement(queued: Bool = false) {
        if queued {
            queue = WireFollowUpQueue(count: 1, previews: [calls.last!.text], annotationIds: nil)
        } else {
            durableMessages["s"] = [TranscriptMessage(id: "server-user", role: "user", text: calls.last!.text, tools: [])]
        }
        continuation?.resume(throwing: ClientError.disconnected)
        continuation = nil
    }
    var pendingInteractions: [WireInteractionRequest] = []
    func ask() {
        pendingInteractions = [WireInteractionRequest(id: "interaction_shown", sessionId: "s", turnId: "run", toolCallId: "tool",
            kind: .value1, title: "Name?", createdAt: "2026-10-12T00:00:00Z")]
    }
    var running = false
    func beginRun() { running = true }
    var calls: [WirePromptInput] = []
    var continuation: CheckedContinuation<WirePromptSubmission, any Error>?
    var aborted: [String] = []
    /// The server's queue. Like the server, the stub announces each change on
    /// the session's stream.
    var queue = WireFollowUpQueue(count: 0, previews: [], annotationIds: nil) { didSet { queueRevision += 1 } }
    private var queueRevision = 0
    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt {
        snapshotReads += 1
        if let snapshotFailure { throw snapshotFailure }
        var value = SessionExcerpt(id: id, title: "Test", sourceTitle: "Test", model: "m", thinking: "high", workspace: "w", date: "", messages: [])
        value.messages = durableMessages[id] ?? []
        value.followUps = try FollowUpState(queue)
        value.activeRunID = running ? "run" : nil
        value.pendingInteractions = pendingInteractions
        return value
    }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {
        var announced = queueRevision
        await receive(try snapshot(id))
        while true {
            try await Task.sleep(for: .milliseconds(5))
            guard queueRevision != announced else { continue }
            announced = queueRevision
            await receive(try snapshot(id))
        }
    }
    func submit(_ session: String, input: WirePromptInput) async throws -> WirePromptSubmission {
        calls.append(input)
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func acknowledge(_ session: String = "s", queued: Bool = false, turn: String? = nil) {
        queue = WireFollowUpQueue(count: queued ? 1 : 0, previews: queued ? ["Queued prompt"] : [], annotationIds: nil)
        let reservation = queued && turn == nil ? nil : WireTurnReservation(sessionId: session, turnId: turn ?? "turn")
        continuation?.resume(returning: WirePromptSubmission(reservation: reservation, queued: queued, queue: queue))
        continuation = nil
    }
    func reject(_ error: ClientError) { continuation?.resume(throwing: error); continuation = nil }
    func holdQueue(_ preview: String, failure: String) {
        queue = WireFollowUpQueue(count: 1, previews: [preview], annotationIds: nil,
                                  admissionFailure: WireFollowUpAdmissionFailure(message: failure))
    }
    func restoreFollowUps(_ session: String) async throws -> WireRestoreFollowUpsResult {
        queue = WireFollowUpQueue(count: 0, previews: [], annotationIds: nil)
        return WireRestoreFollowUpsResult(messages: [WirePromptInput(text: "Restored", attachmentIds: ["attachment"], annotationIds: nil)], queue: queue)
    }
    var promotions = 0
    func queueFollowUp(_ preview: String) { queue = WireFollowUpQueue(count: 1, previews: [preview], annotationIds: nil) }
    func promoteFollowUps(_ session: String) async throws -> WirePromoteFollowUpsResult {
        promotions += 1
        queue = WireFollowUpQueue(count: 0, previews: [], annotationIds: nil)
        return WirePromoteFollowUpsResult(promoted: 1, queue: queue)
    }
    func abort(_ session: String, turn: String) async throws { aborted.append(turn) }
}

@MainActor struct SessionOperationsTests {
    private func wait(_ condition: () async -> Bool) async throws {
        try await eventually { await condition() }
    }
    private func store(_ client: MutationStub) async throws -> SessionStore {
        let session = try await client.snapshot("s")
        let state = SessionStore(fixture: Fixture(sessions: [session]), client: client)
        state.attach()
        try await wait { state.connectionState == .connected }
        return state
    }
    /// Whether the store's server can't serve it, as the window sets it.
    @MainActor private final class ServerDown { var value = true }

    @Test func aSessionWhoseServerIsDownSendsNoChangesUntilItIsBack() async throws {
        _ = NSApplication.shared
        let client = MutationStub()
        await client.beginRun()
        await client.queueFollowUp("Queued prompt")
        let state = try await store(client)
        defer { state.detach() }
        try await wait { state.running }
        let down = ServerDown()
        state.serverUnavailable = { down.value }
        state.ui.draft = "Hello"
        state.send()
        state.abortRun()
        state.changeQueue(.promote)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await client.calls.isEmpty)
        #expect(await client.aborted.isEmpty)
        #expect(await client.promotions == 0)
        #expect(state.ui.draft == "Hello")

        down.value = false
        state.changeQueue(.promote)
        try await wait { await client.promotions == 1 }
        state.abortRun()
        try await wait { await client.aborted == ["run"] }
    }

    @Test func acknowledgementClearsOnlyTheSubmittedDraftAndDoesNotInventMessages() async throws {
        let client = MutationStub()
        let state = try await store(client)
        defer { state.detach() }
        state.ui.draft = "Original"
        state.send(); state.send()
        try await wait { await client.calls.count == 1 }
        #expect(state.operations.submission == .pending)
        #expect(state.ui.draft == "Original")
        state.ui.draft = "Next message"
        await client.acknowledge()
        try await wait { state.operations.submission == .acknowledged("Sent") }
        #expect(state.ui.draft == "Next message")
        #expect(state.messages == [])
        #expect(await client.calls.count == 1)
    }
    @Test func aComposerSendTargetsTheShownRequestAndAnOldServerRefusalKeepsDraftAndAttachments() async throws {
        _ = NSApplication.shared
        let client = MutationStub()
        await client.beginRun()
        await client.ask()
        let state = try await store(client)
        defer { state.detach() }
        try await wait { state.dockedInteraction?.requestID == "interaction_shown" }
        let focus = state.ui.composerFocus
        await client.queueFollowUp("Waiting")
        try await wait { state.operations.queue?.count == 1 }
        state.send()
        #expect(await client.promotions == 0)
        #expect(await client.calls.isEmpty)
        state.ui.draft = "Change direction"
        state.ui.serverAttachmentIDs = ["attachment"]
        state.send(); state.send()
        try await wait { await client.calls.count == 1 }
        let sent = await client.calls.first
        #expect(sent?.declineInteractionId == "interaction_shown")
        #expect(sent?.attachmentIds == ["attachment"])
        await client.reject(.http(400))
        try await wait { state.operations.startFailure?.contains("Update Kit Server") == true }
        #expect(state.ui.draft == "Change direction")
        #expect(state.ui.serverAttachmentIDs == ["attachment"])
        #expect(state.ui.composerFocus == focus)
        #expect(state.dockedInteraction?.requestID == "interaction_shown")
    }

    @Test func rejectedAndAmbiguousSubmissionsKeepDraftWithoutAutomaticRetry() async throws {
        let client = MutationStub()
        let state = try await store(client)
        defer { state.detach() }
        state.ui.draft = "Keep me"
        state.ui.serverAttachmentIDs = ["attachment"]
        state.send()
        try await wait { await client.calls.count == 1 }
        await client.reject(.http(400))
        try await wait { if case .failed = state.operations.submission { true } else { false } }
        #expect(state.ui.draft == "Keep me")
        #expect(state.ui.serverAttachmentIDs == ["attachment"])
        state.send()
        try await wait { await client.calls.count == 2 }
        await client.reject(.disconnected)
        try await wait { state.operations.recovery == .ready }
        #expect(await client.calls.count == 2)
        #expect(state.ui.draft == "Keep me")
        #expect(state.ui.serverAttachmentIDs == ["attachment"])
    }
    @Test(arguments: [false, true]) func lostAcknowledgementResynchronizesWithoutReplaying(queued: Bool) async throws {
        let client = MutationStub()
        let state = try await store(client)
        defer { state.detach() }
        state.ui.draft = "Accepted despite lost response"
        state.send()
        try await wait { await client.calls.count == 1 }
        await client.acceptThenLoseAcknowledgement(queued: queued)
        try await wait { state.operations.recovery == .ready && state.connectionState == .connected }
        #expect(state.ui.draft == "Accepted despite lost response")
        #expect(state.operations.submission == .idle)
        if queued {
            #expect(state.operations.queue?.previews == ["Accepted despite lost response"])
        } else {
            #expect(state.messages.map(\.id) == ["server-user"])
            #expect(state.messages.map(\.text) == ["Accepted despite lost response"])
        }
        #expect(await client.calls.count == 1)
        state.send()
        try await wait { await client.calls.count == 2 }
        await client.acknowledge()
        try await wait { state.ui.draft.isEmpty }
        #expect(await client.calls.count == 2)
    }

    @Test func failedRecoveryRetriesOnlyReadsUntilExplicitResubmission() async throws {
        let client = MutationStub()
        let state = try await store(client)
        defer { state.detach() }
        state.ui.draft = "Keep this draft"
        state.send()
        try await wait { await client.calls.count == 1 }
        await client.failSnapshots(.disconnected)
        await client.acceptThenLoseAcknowledgement()
        try await wait { if case .failed = state.operations.recovery { true } else { false } }
        #expect(state.ui.draft == "Keep this draft")
        state.send()
        #expect(await client.calls.count == 1)
        await client.failSnapshots(nil)
        state.attach()
        try await wait { state.operations.recovery == .ready && state.connectionState == .connected }
        #expect(state.messages.map(\.text) == ["Keep this draft"])
        #expect(await client.calls.count == 1)
        state.ui.draft = "User chose to send this"
        state.send()
        try await wait { await client.calls.count == 2 }
        #expect(await client.calls.last?.text == "User chose to send this")
        await client.acknowledge()
        try await wait { state.ui.draft.isEmpty }
    }

    @Test func recoveryAfterSwitchDoesNotReplaceAnotherSessionsDraft() async throws {
        let client = MutationStub()
        let state = try await store(client)
        defer { state.detach() }
        state.ui.draft = "Session A"
        state.send()
        try await wait { await client.calls.count == 1 }
        state.select("b")
        state.ui.draft = "Session B"
        await client.acceptThenLoseAcknowledgement()
        // The acknowledgement is lost on purpose: wait for nothing to change.
        try await Task.sleep(for: .milliseconds(30))
        #expect(state.ui.draft == "Session B")
        #expect(state.messages.map(\.text) == [])
        state.select("s")
        try await wait { state.operations.recovery == .ready }
        #expect(state.ui.draft == "Session A")
        #expect(state.messages.map(\.text) == ["Session A"])
        state.ui.draft = "New draft while reviewing"
        #expect(state.ui.draft == "New draft while reviewing")
        #expect(await client.calls.count == 1)
    }

    @Test func acknowledgementAfterSessionSwitchClearsTheOriginalDraftOnReturn() async throws {
        let client = MutationStub()
        let state = try await store(client)
        defer { state.detach() }
        state.ui.draft = "Session A"
        state.send()
        try await wait { await client.calls.count == 1 }
        state.select("b")
        state.ui.draft = "Session B"
        await client.acknowledge()
        // The acknowledgement shows once the original session is selected
        // again, which the assertions below check.
        try await Task.sleep(for: .milliseconds(30))
        #expect(state.ui.draft == "Session B")
        state.select("s")
        #expect(state.ui.draft == "")
        #expect(state.operations.submission == .acknowledged("Sent"))
    }
    @Test func queuedAcknowledgementAndRestoreUseServerPayload() async throws {
        let client = MutationStub()
        let state = try await store(client)
        defer { state.detach() }
        state.ui.draft = "Follow up"
        state.send()
        try await wait { await client.calls.count == 1 }
        await client.acknowledge(queued: true)
        try await wait { state.operations.submission == .acknowledged("Queued") }
        #expect(state.ui.draft == "")
        // The session stream shows the queue, apart from the responses.
        try await wait { state.operations.queue?.previews == ["Queued prompt"] }
        state.changeQueue(.edit)
        try await wait { !state.operations.queuePending }
        #expect(state.ui.draft == "Restored")
        #expect(state.ui.serverAttachmentIDs == ["attachment"])
        try await wait { state.operations.queue?.count == 0 }
    }
    @Test func returnInAnEmptyComposerSendsTheQueueToTheRunningTurn() async throws {
        let client = MutationStub()
        await client.beginRun()
        await client.queueFollowUp("Also run the split tree tests")
        let state = try await store(client)
        defer { state.detach() }
        try await wait { state.operations.queue?.count == 1 }
        state.ui.draft = "  "
        state.send()
        try await wait { await client.promotions == 1 }
        try await wait { state.operations.queue?.count == 0 }
        #expect(await client.calls.isEmpty)
    }
    @Test func queuedReceiptBecomesSentOnceItsTurnIsObserved() async throws {
        let client = MutationStub()
        let operations = SessionOperations()
        func session(turns: [String]) -> SessionExcerpt {
            var value = SessionExcerpt(id: "s", title: "Test", sourceTitle: "Test", model: "m", thinking: "high", workspace: "w", date: "", messages: [])
            value.observedTurns = turns
            return value
        }
        func submit() async throws {
            operations.submit(client: client, session: "s", input: WirePromptInput(text: "Follow up", attachmentIds: nil, annotationIds: nil),
                              draft: .init(text: "Follow up", notes: [:], attachmentIDs: []), uncertain: {}, acknowledged: {})
            try await wait { await client.continuation != nil }
        }

        operations.reconcile(session(turns: ["earlier"]))
        try await submit()
        await client.acknowledge(queued: true, turn: "first")
        try await wait { operations.submission == .acknowledged("Queued") }
        operations.reconcile(session(turns: ["earlier"]))
        #expect(operations.submission == .acknowledged("Queued"))
        operations.reconcile(session(turns: ["earlier", "first"]))
        #expect(operations.submission == .acknowledged("Sent"))

        // A turn observed before its acknowledgement arrives still settles the receipt.
        try await submit()
        operations.reconcile(session(turns: ["earlier", "first", "second"]))
        await client.acknowledge(queued: true, turn: "second")
        try await wait { operations.submission == .acknowledged("Queued") }
        operations.reconcile(session(turns: []))
        #expect(operations.submission == .acknowledged("Sent"))
    }

    @Test func queueChangesFromTheSessionStreamReachTheTray() throws {
        let operations = SessionOperations()
        var session = SessionExcerpt(id: "s", title: "Test", sourceTitle: "Test", model: "m", thinking: "high", workspace: "w", date: "", messages: [])
        session.followUps = try FollowUpState(WireFollowUpQueue(count: 0, previews: [], annotationIds: nil))
        operations.reconcile(session)
        #expect(operations.queue?.count == 0)
        // Another client queues a message, and it then cannot start.
        session.followUps = try FollowUpState(WireFollowUpQueue(count: 1, previews: ["From another client"], annotationIds: nil))
        operations.reconcile(session)
        #expect(operations.queue?.previews == ["From another client"])
        session.followUps = try FollowUpState(WireFollowUpQueue(count: 1, previews: ["From another client"], annotationIds: nil,
                                                                admissionFailure: WireFollowUpAdmissionFailure(message: "attachment is unavailable")))
        operations.reconcile(session)
        #expect(operations.queue?.admissionFailure == "attachment is unavailable")
        session.followUps = try FollowUpState(WireFollowUpQueue(count: 0, previews: [], annotationIds: nil))
        operations.reconcile(session)
        #expect(operations.queue?.count == 0)
    }

    @Test func aSubmissionsResponseDoesNotReplaceTheNewerQueueFromTheStream() async throws {
        let client = MutationStub()
        let operations = SessionOperations()
        var session = SessionExcerpt(id: "s", title: "Test", sourceTitle: "Test", model: "m", thinking: "high", workspace: "w", date: "", messages: [])
        session.followUps = try FollowUpState(WireFollowUpQueue(count: 0, previews: [], annotationIds: nil))
        operations.reconcile(session)
        operations.submit(client: client, session: "s", input: WirePromptInput(text: "Follow up", attachmentIds: nil, annotationIds: nil),
                          draft: .init(text: "Follow up", notes: [:], attachmentIDs: []), uncertain: {}, acknowledged: {})
        try await wait { await client.continuation != nil }
        // The message is queued and starts as the running turn ends. The
        // stream shows the emptied queue before the response, which still
        // lists the message, arrives.
        operations.reconcile(session)
        await client.acknowledge(queued: true)
        try await wait { operations.submission == .acknowledged("Queued") }
        #expect(operations.queue?.count == 0)
    }

    @Test func aPromptRefusedBehindAHeldQueueSaysHowToContinue() async throws {
        let client = MutationStub()
        await client.holdQueue("Read the notes", failure: "attachment is unavailable")
        let state = try await store(client)
        defer { state.detach() }
        try await wait { state.operations.queue?.admissionFailure == "attachment is unavailable" }
        state.ui.draft = "Something else"
        state.send()
        try await wait { await client.calls.count == 1 }
        await client.reject(.http(409))
        try await wait { state.operations.startFailure != nil }
        #expect(state.operations.startFailure == "Edit or clear the queued messages before sending a new one.")
    }

    @Test func abortWaitsForAuthoritativeTerminalState() async throws {
        let client = MutationStub()
        let operations = SessionOperations()
        var session = try await client.snapshot("s")
        session.activeRunID = "run"
        operations.reconcile(session)
        operations.abort(client: client, session: "s", turn: "run")
        try await wait { await client.aborted.count == 1 }
        #expect(operations.abortingRun == "run")
        operations.reconcile(session)
        #expect(operations.abortingRun == "run")
        session.activeRunID = nil
        operations.reconcile(session)
        #expect(operations.abortingRun == nil)
    }
    @Test func renderLiveComposerQueueAndControls() async throws {
        let client = MutationStub()
        await client.beginRun()
        let state = try await store(client)
        defer { state.detach() }
        state.ui.draft = "Follow up"
        state.send()
        try await wait { await client.calls.count == 1 }
        await client.acknowledge(queued: true)
        try await wait { state.operations.submission == .acknowledged("Queued") }
        state.ui.draft = "Also check cancellation when the window closes."
        for dark in [false, true] {
            let theme = ThemeConfiguration.decode("").theme(dark: dark)
            let view = VStack(spacing: 12) {
                Spacer(minLength: 0)
                ComposerView(state: state)
            }.environment(\.mica, theme).environment(\.colorScheme, dark ? .dark : .light)
                .foregroundStyle(theme.text).background(theme.surface).frame(width: 840, height: 320)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 840, height: 320))
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/kit-live-composer-\(dark ? "dark" : "light").png"))
            #expect(state.running)
            #expect(state.operations.queue?.count == 1)
        }
    }

    @Test func retryCountdownUsesServerDeadline() {
        let now = Date(timeIntervalSince1970: 0)
        #expect(ActivityLine.secondsRemaining("1970-01-01T00:00:05.500Z", now: now) == 6)
        #expect(ActivityLine.secondsRemaining("1970-01-01T00:00:05Z", now: now.addingTimeInterval(10)) == 0)
    }
}

extension SessionOperationsTests {
    @Test func annotationOnlyPromptSendsOrderedIDsAndRejectsStaleDrafts() async throws {
        let client = MutationStub()
        let state = try await store(client)
        defer { state.detach() }
        let anchor = WireAnnotationAnchor(kind: .value0, workspaceFile: .init(workspaceId: "workspace_test",
            path: "main.swift", fileRevision: "file_test", startLine: 1, endLine: 1), workingTreeDiff: nil)
        let first = try FileAnnotation(id: 1, anchor: anchor, body: "First", source: "source", stale: false, complete: true)
        let second = try FileAnnotation(id: 2, anchor: anchor, body: "Second", source: "source", stale: false, complete: true)
        state.annotationState.observe([first, second])
        state.send()
        try await wait { await client.calls.count == 1 }
        #expect(await client.calls.first?.text == "")
        #expect(await client.calls.first?.annotationIds == [1, 2])
        await client.acknowledge()
        try await wait { state.operations.submission == .acknowledged("Sent") }
        state.annotationState.observe([try FileAnnotation(id: 3, anchor: anchor, body: "Stale", source: "source", stale: true, complete: true)])
        state.send()
        #expect(await client.calls.count == 1)
        #expect(state.annotationState.records.map(\.id) == [3])
    }
}
