import Foundation
import KitPresentation
import Synchronization
import Testing
@testable import Kit

/// A server's session "s" and its background tasks: the test emits the
/// session's updates, and a script answers each log read.
private actor TaskServer: BackgroundTaskClient {
    nonisolated let serverID = "task-test"
    nonisolated let isDemo = false
    private var receiver: (@Sendable (SessionExcerpt) async -> Void)?
    /// Each log read, as "task@offset".
    private(set) var reads: [String] = []
    private(set) var cancelled: [String] = []
    private let answer: @Sendable (_ id: String, _ offset: Int64, _ read: Int) throws -> BackgroundTaskLogChunk

    init(answer: @escaping @Sendable (_ id: String, _ offset: Int64, _ read: Int) throws -> BackgroundTaskLogChunk = { _, offset, _ in
        BackgroundTaskLogChunk(data: Data(), offset: offset, nextOffset: offset, size: offset, settled: true)
    }) {
        self.answer = answer
    }

    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {
        receiver = receive
        while !Task.isCancelled { try await Task.sleep(for: .seconds(1)) }
    }
    func emit(_ snapshot: SessionExcerpt) async { await receiver?(snapshot) }
    func ready() -> Bool { receiver != nil }

    func backgroundTasks(session: String, running: Bool, limit: Int) async throws -> [BackgroundTaskRecord] { [] }
    func backgroundTaskPage(session: String, listing: BackgroundTaskListing, limit: Int,
                            cursor: String?) async throws -> BackgroundTaskPage {
        BackgroundTaskPage(tasks: [], nextCursor: nil)
    }
    func cancelBackgroundTask(session: String, id: String) async throws -> BackgroundTaskRecord {
        cancelled.append(id)
        throw ClientError.http(409)
    }
    func readBackgroundTaskLog(session: String, id: String, offset: Int64) async throws -> BackgroundTaskLogChunk {
        reads.append("\(id)@\(offset)")
        return try answer(id, offset, reads.count)
    }
}

private func task(_ id: String, key: String = "dev", _ status: String = "running") -> BackgroundTaskRecord {
    BackgroundTaskRecord(id: id, sessionID: "s", key: key, command: "make \(key)", status: status,
                         exitCode: status == "completed" ? 0 : nil, signal: nil, cancelledBy: nil,
                         startedAt: "2026-11-01T12:00:00Z", completedAt: status == "running" ? nil : "2026-11-01T12:04:12Z")
}

/// A chunk of `text` at `offset` of a log `size` bytes long.
private func chunk(_ text: String, at offset: Int64, size: Int64? = nil, settled: Bool) -> BackgroundTaskLogChunk {
    let data = Data(text.utf8)
    let next = offset + Int64(data.count)
    return BackgroundTaskLogChunk(data: data, offset: offset, nextOffset: next, size: size ?? next, settled: settled)
}

@MainActor struct TaskLogFollowerTests {
    @Test func aLogIsFollowedUntilItsTaskSettlesAndItIsReadToTheEnd() async throws {
        let server = TaskServer { _, offset, read in
            if read == 1 { return chunk("one\ntw", at: offset, settled: false) }
            return chunk("o\n", at: offset, settled: true)
        }
        let follower = TaskLogFollower()
        follower.follow(task("task_1"), session: "s", client: server)
        try await eventually { follower.complete }
        #expect(follower.lines == ["one", "two"])
        #expect(await server.reads == ["task_1@0", "task_1@6"])
        #expect(follower.failure == nil)
    }

    @Test func aLongLogOpensNearItsEnd() async throws {
        let size = BackgroundTaskLogLines.tailBytes + 5000
        let server = TaskServer { _, offset, _ in
            chunk(String(repeating: "a", count: Int(min(1000, size - offset))), at: offset, size: size, settled: true)
        }
        let follower = TaskLogFollower()
        follower.follow(task("task_1"), session: "s", client: server)
        try await eventually { await server.reads.count >= 2 }
        follower.stop()
        #expect(await Array(server.reads.prefix(2)) == ["task_1@0", "task_1@5000"])
    }

    @Test func aFailedReadIsShownAndFollowingAgainResumesWhereItStopped() async throws {
        let server = TaskServer { _, offset, read in
            if read == 1 { return chunk("a\n", at: offset, settled: false) }
            if read == 2 { throw ClientError.http(500) }
            return chunk("b\n", at: offset, settled: true)
        }
        let follower = TaskLogFollower()
        follower.follow(task("task_1"), session: "s", client: server)
        try await eventually { follower.failure != nil }
        #expect(follower.lines == ["a"])
        follower.follow(task("task_1"), session: "s", client: server)
        try await eventually { follower.complete }
        #expect(follower.lines == ["a", "b"])
        #expect(follower.failure == nil)
        #expect(await server.reads == ["task_1@0", "task_1@2", "task_1@2"])
    }

    @Test func followingAnotherTaskStartsItsLogOver() async throws {
        let server = TaskServer { id, offset, _ in chunk("\(id)\n", at: offset, settled: true) }
        let follower = TaskLogFollower()
        follower.follow(task("task_1"), session: "s", client: server)
        try await eventually { follower.complete }
        follower.follow(task("task_2", key: "tests"), session: "s", client: server)
        try await eventually { follower.complete && follower.taskID == "task_2" }
        #expect(follower.lines == ["task_2"])
        #expect(await server.reads == ["task_1@0", "task_2@0"])
    }
}

@MainActor struct TaskTabLifecycleTests {
    private func session(_ tasks: [BackgroundTaskRecord]?) -> SessionExcerpt {
        var value = SessionExcerpt(id: "s", title: "Tasks", sourceTitle: "", model: "m", thinking: "high",
                                   workspace: "Test", date: "", messages: [])
        value.tasks = tasks
        return value
    }

    /// A store showing session "s", whose first update lists `initial`.
    private func setup(_ initial: [BackgroundTaskRecord] = []) async throws -> (SessionStore, TaskServer) {
        let server = TaskServer()
        let store = SessionStore(fixture: Fixture(sessions: [session(nil)]), client: server)
        store.taskTabLinger = .milliseconds(10)
        store.attach()
        try await eventually { await server.ready() }
        await server.emit(session(initial))
        try await eventually { store.selectedSnapshot?.tasks != nil }
        return (store, server)
    }

    @Test func aTaskRunningWhenTheSessionOpensGetsNoTab() async throws {
        let (store, _) = try await setup([task("task_1")])
        defer { store.detach() }
        #expect(store.ui.workspace.panes == [.conversation])
    }

    @Test func aTaskThatStartsOpensItsTabWithoutTakingFocusAndOneKeyKeepsOneTab() async throws {
        let (store, server) = try await setup()
        defer { store.detach() }
        await server.emit(session([task("task_1")]))
        try await eventually { store.ui.workspace.panes.contains(.task("dev")) }
        #expect(store.ui.workspace.panes == [.conversation, .task("dev")])
        #expect(store.ui.workspace.selected == .conversation)
        await server.emit(session([task("task_1", "completed"), task("task_2")]))
        try await eventually { store.selected?.latestTask(key: "dev")?.id == "task_2" }
        #expect(store.ui.workspace.panes == [.conversation, .task("dev")])
    }

    @Test func anUntouchedTabClosesAfterItsTaskSettles() async throws {
        let (store, server) = try await setup()
        defer { store.detach() }
        await server.emit(session([task("task_1")]))
        try await eventually { store.ui.workspace.panes.contains(.task("dev")) }
        await server.emit(session([task("task_1", "completed")]))
        try await eventually { store.ui.workspace.panes == [.conversation] }
    }

    @Test func aShownTabStaysAfterItsTaskSettles() async throws {
        let (store, server) = try await setup()
        defer { store.detach() }
        await server.emit(session([task("task_1")]))
        try await eventually { store.ui.workspace.panes.contains(.task("dev")) }
        store.touchTaskTab("dev")
        await server.emit(session([task("task_1", "completed")]))
        try await eventually { store.selected?.latestTask(key: "dev")?.running == false }
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.ui.workspace.panes == [.conversation, .task("dev")])
    }

    @Test func stoppingATaskTheServerRefusesEndsItsStopping() async throws {
        let (store, server) = try await setup([task("task_1")])
        defer { store.detach() }
        store.stopTask(task("task_1"))
        #expect(store.stoppingTasks == ["task_1"])
        try await eventually { store.stoppingTasks.isEmpty }
        #expect(await server.cancelled == ["task_1"])
    }
}
