import Foundation
import KitClient
import Synchronization
import Testing
@testable import Kit

struct StubServerTests {
    @Test func watchDeliversInitialSnapshotAndLiveUpdates() async throws {
        let initial = SessionTesting.session("s1")
        let server = StubServer(sessions: [initial])
        let client = StubClient(serverID: "studio", server: server)

        let received = Mutex<[SessionExcerpt]>([])
        let watchTask = Task {
            try await client.watch("s1") { snapshot in
                received.withLock { $0.append(snapshot) }
            }
        }
        defer { watchTask.cancel() }

        for _ in 0..<200 where received.withLock({ $0.count }) < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(received.withLock({ $0.count }) == 1)

        _ = try await client.submit("s1", input: WirePromptInput(text: "Hello", attachmentIds: nil, annotationIds: nil))

        for _ in 0..<200 where received.withLock({ $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let snapshots = received.withLock { $0 }
        #expect(snapshots.count == 2)
        #expect(snapshots.last?.messages.last?.text == "Hello")
        #expect(snapshots.last?.activeRunID != nil)
    }

    @Test func dockScenarioWalksThroughAllThreeInteractions() async throws {
        let scenario = try #require(UITestScenarios.make("dock"))
        let server = try #require(scenario.servers.first)
        let client = scenario.network.client(for: server)
        let sessions = try await client.sessions()
        let session = try #require(sessions.first)

        _ = try await client.submit(session.id, input: WirePromptInput(text: "Start", attachmentIds: nil, annotationIds: nil))
        try await waitUntil { (try? await client.snapshot(session.id).pendingInteractions?.first?.id) == "interaction_select" }

        try await client.respond(session.id, input: WireInteractionResponse(
            requestId: "interaction_select", cancelled: false, confirmed: nil, value: nil, selectedOptionId: "green", answers: nil
        ))
        try await waitUntil { (try? await client.snapshot(session.id).pendingInteractions?.first?.id) == "interaction_confirm" }

        try await client.respond(session.id, input: WireInteractionResponse(
            requestId: "interaction_confirm", cancelled: false, confirmed: false, value: nil, selectedOptionId: nil, answers: nil
        ))
        try await waitUntil { (try? await client.snapshot(session.id).pendingInteractions?.first?.id) == "interaction_guided" }

        try await client.respond(session.id, input: WireInteractionResponse(
            requestId: "interaction_guided", cancelled: false, confirmed: nil, value: nil, selectedOptionId: nil, answers: [:]
        ))
        try await waitUntil {
            guard let snap = try? await client.snapshot(session.id) else { return false }
            return (snap.pendingInteractions ?? []).isEmpty && snap.activeRunID == nil && snap.messages.last?.text == "done"
        }
    }

    @Test func bashCommandsSimulateCompletionFailureAndAbort() async throws {
        let scenario = try #require(UITestScenarios.make("shell"))
        let server = try #require(scenario.servers.first)
        let client = scenario.network.client(for: server)
        let session = try #require(try await client.sessions().first)

        let ok = try await client.startBash(session.id, input: WireBashExecutionInput(
            executionId: "bash_ok", command: "echo hi", excludeFromContext: false
        ))
        #expect(ok.status == "completed")
        #expect(ok.exitCode == 0)
        #expect(ok.output == "hi\n")
        #expect(!ok.excluded)

        let failed = try await client.startBash(session.id, input: WireBashExecutionInput(
            executionId: "bash_fail", command: "echo broke; exit 3", excludeFromContext: true
        ))
        #expect(failed.exitCode == 3)
        #expect(failed.excluded)

        let running = try await client.startBash(session.id, input: WireBashExecutionInput(
            executionId: "bash_run", command: "sleep 30", excludeFromContext: false
        ))
        #expect(running.running)
        #expect(try await client.snapshot(session.id).activeBashID == "bash_run")

        try await client.abortBash(session.id, id: "bash_run")
        let aborted = try await client.bash(session.id, id: "bash_run")
        #expect(aborted.status == "aborted")
        #expect(try await client.snapshot(session.id).activeBashID == nil)
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for stub server state transition")
    }
}
