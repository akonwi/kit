import Foundation
import KitClient
import Synchronization
import Testing
@testable import KitTerminal

private actor MockTaskLogClient: BackgroundTaskClient {
    nonisolated let serverID = "byte-follower-test"
    nonisolated let isDemo = false

    struct State {
        var data: Data
        var settled: Bool
        var failRemaining: Int
    }

    nonisolated let state: Mutex<State>

    init(text: String, settled: Bool, failCount: Int = 0) {
        self.state = Mutex(State(data: Data(text.utf8), settled: settled, failRemaining: failCount))
    }

    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
    func backgroundTasks(session: String, running: Bool, limit: Int) async throws -> [BackgroundTaskRecord] { [] }
    func backgroundTaskPage(session: String, listing: BackgroundTaskListing, limit: Int,
                            cursor: String?) async throws -> BackgroundTaskPage {
        BackgroundTaskPage(tasks: [], nextCursor: nil)
    }
    func cancelBackgroundTask(session: String, id: String) async throws -> BackgroundTaskRecord {
        throw ClientError.http(409)
    }

    func readBackgroundTaskLog(session: String, id: String, offset: Int64) async throws -> BackgroundTaskLogChunk {
        let snapshot = state.withLock { s -> (Data, Bool, Bool) in
            if s.failRemaining > 0 {
                s.failRemaining -= 1
                return (Data(), false, true)
            }
            return (s.data, s.settled, false)
        }
        if snapshot.2 {
            throw ClientError.http(503)
        }
        let data = snapshot.0
        let start = Int(min(offset, Int64(data.count)))
        let slice = start < data.count ? data.subdata(in: start..<data.count) : Data()
        return BackgroundTaskLogChunk(
            data: slice,
            offset: offset,
            nextOffset: offset + Int64(slice.count),
            size: Int64(data.count),
            settled: snapshot.1
        )
    }
}

@MainActor struct TaskLogByteFollowerTests {
    private func task(_ id: String) -> BackgroundTaskRecord {
        BackgroundTaskRecord(
            id: id, sessionID: "s", key: "dev", command: "make",
            status: "running", exitCode: nil, signal: nil, cancelledBy: nil,
            startedAt: "2026-11-01T12:00:00Z", completedAt: nil
        )
    }

    @Test func retriesTransientFailureAndRecovers() async throws {
        let client = MockTaskLogClient(text: "recovered\n", settled: true, failCount: 1)
        let follower = TaskLogByteFollower()
        var received: [UInt8] = []
        follower.attachConsumer { bytes, _ in received.append(contentsOf: bytes) }

        follower.follow(task("task_1"), session: "s", client: client)
        try await eventually { follower.complete }
        #expect(follower.failure == nil)
        #expect(String(decoding: received, as: UTF8.self) == "recovered")
    }

    @Test func clearsStateWhenTaskOrClientBecomesNil() async throws {
        let client = MockTaskLogClient(text: "hello\n", settled: true)
        let follower = TaskLogByteFollower()
        follower.follow(task("task_1"), session: "s", client: client)
        try await eventually { follower.complete }

        let before = follower.generation
        follower.follow(nil, session: "s", client: client)
        #expect(follower.generation != before)
        #expect(!follower.complete)
        #expect(!follower.hasOutput)
        #expect(follower.taskID == nil)
        #expect(follower.sessionID == nil)
    }

    @Test func resetsGenerationWhenSessionChangesForSameTaskID() async throws {
        let client = MockTaskLogClient(text: "first\n", settled: true)
        let follower = TaskLogByteFollower()
        var seenGenerations: [UInt64] = []
        follower.attachConsumer { _, gen in seenGenerations.append(gen) }

        follower.follow(task("task_1"), session: "s1", client: client)
        try await eventually { follower.complete }
        let gen1 = follower.generation

        follower.follow(task("task_1"), session: "s2", client: client)
        try await eventually { follower.complete && follower.generation != gen1 }
        #expect(seenGenerations.contains(gen1))
        #expect(seenGenerations.contains(follower.generation))
    }
}
