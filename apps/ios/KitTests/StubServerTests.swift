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

    @Test func sessionListUsesTwoSaveableServersWithSeparateCatalogs() async throws {
        let scenario = try #require(UITestScenarios.make("session-list"))
        #expect(scenario.servers.map(\.name) == ["studio", "ranger"])
        var catalogs: [String: Set<String>] = [:]
        for server in scenario.servers {
            #expect(SavedServer.validName(server.name))
            let client = scenario.network.client(for: server)
            catalogs[server.name] = Set(try await client.sessions().map(\.id))
        }
        #expect(catalogs == ["studio": ["focus", "helper", "lab", "contrast", "notes"], "ranger": ["overview"]])
    }

    @Test func smokeAndChangesScenariosServeDiffsFilesAndSubagents() async throws {
        let smoke = try #require(UITestScenarios.make("smoke"))
        let server = try #require(smoke.servers.first)
        let client = smoke.network.client(for: server)
        let session = try #require(try await client.sessions().first)

        let catalog = try await client.diffTargets(session.id)
        #expect(catalog.targets?.count == 2)
        let working = try #require(catalog.targets?.first)
        let page = try await client.observeDiff(session.id, input: WireObserveDiffInput(
            workspaceId: catalog.workspaceId, targetReference: working.reference,
            expectedTargetId: working.targetId, expectedTargetRevision: nil, pageSize: nil, cursor: nil
        ))
        #expect(page.files?.map(\.path) == ["README.md", "Sources/App.swift"])

        let index = try await client.fileIndex(session.id, refresh: false)
        #expect(index.paths == ["docs/pairing.md"])

        let transcript = try await client.subagentTranscript(session: session.id, conversation: "conv_reviewer")
        #expect(transcript.count == 2)
    }

    @Test func bashCommandsSimulateCompletionFailureAndAbort() async throws {
        let scenario = try #require(UITestScenarios.make("composer"))
        let server = try #require(scenario.servers.first)
        let client = scenario.network.client(for: server)
        let session = try #require(try await client.sessions().first)

        let ok = try await client.startBash(session.id, input: WireBashExecutionInput(
            executionId: "bash_ok", command: "echo hi", excludeFromContext: false
        ))
        #expect(ok.status == "completed")
        #expect(ok.exitCode == 0)

        let running = try await client.startBash(session.id, input: WireBashExecutionInput(
            executionId: "bash_run", command: "sleep 30", excludeFromContext: false
        ))
        #expect(running.running)
        try await client.abortBash(session.id, id: "bash_run")
        #expect(try await client.bash(session.id, id: "bash_run").status == "aborted")
    }
}
