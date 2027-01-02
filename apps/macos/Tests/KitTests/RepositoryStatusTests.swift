import Foundation
import Testing
@testable import Kit

private actor RepositoryClient: SessionVCSClient {
    nonisolated let serverID = "vcs-test"
    nonisolated let isDemo = false
    var receiver: (@Sendable (SessionExcerpt) async -> Void)?
    var calls = 0
    var status: WireVCSStatus? = .init(pullRequest: nil, root: "/tmp/repo", head: .init(kind: .value0, name: "main", oid: nil), dirty: false)
    var fail = false
    /// Whether new streams hold their first response until `release`.
    private var holding = false
    private var held: [Int: CheckedContinuation<Void, Never>] = [:]
    /// The streams whose first response the client has taken in.
    var delivered: Set<Int> = []
    func sessions() async throws -> [SessionExcerpt] { [Self.value] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { Self.value }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {
        receiver = receive
        await receive(Self.value)
        try await Task.sleep(for: .seconds(60))
    }
    private var subscribers: [UUID: AsyncThrowingStream<WireSessionVCSStatus, Error>.Continuation] = [:]
    var snapshotReads = 0
    func vcs(_ id: String) async throws -> WireSessionVCSStatus {
        snapshotReads += 1
        return .init(sessionId: id, cwd: resultCWD, status: status)
    }
    func watchVCS(_ id: String, receive: @escaping @Sendable (WireSessionVCSStatus) async -> Void) async throws {
        calls += 1
        let call = calls
        let token = UUID()
        let (stream, continuation) = AsyncThrowingStream<WireSessionVCSStatus, Error>.makeStream()
        subscribers[token] = continuation
        defer { subscribers.removeValue(forKey: token); continuation.finish() }
        let initial = WireSessionVCSStatus(sessionId: id, cwd: resultCWD, status: status)
        if holding { await withCheckedContinuation { held[call] = $0 } }
        if fail { throw ClientError.http(500) }
        await receive(initial)
        delivered.insert(call)
        for try await update in stream { await receive(update) }
    }
    var resultCWD = "/tmp/repo"
    func holdResponses() { holding = true }
    /// Delivers the response held for stream `call`, counting from 1.
    func release(_ call: Int) { held.removeValue(forKey: call)?.resume() }
    func change(_ status: WireVCSStatus?, fail: Bool = false) {
        self.status = status; self.fail = fail
        for continuation in subscribers.values {
            if fail { continuation.finish(throwing: ClientError.http(500)) }
            else { continuation.yield(.init(sessionId: "session", cwd: resultCWD, status: status)) }
        }
    }
    func emit(_ value: SessionExcerpt) async { await receiver?(value) }
    static let value = SessionExcerpt(id: "session", title: "Repository", sourceTitle: "Test", model: "p/m",
        thinking: "off", workspace: "repo", cwd: "/tmp/repo", date: "", messages: [])
}

@MainActor struct RepositoryStatusTests {
    @Test func initialStatusPushUpdatesAndReconnectWithoutPolling() async throws {
        let client = RepositoryClient()
        let replica = SessionReplica(sessions: [RepositoryClient.value], client: client)
        replica.attach()
        defer { replica.detach() }
        try await eventually { WorkspaceLocation.repositoryLabel(replica.snapshot) == "main" }
        #expect(WorkspaceLocation.repositoryLabel(replica.snapshot) == "main")
        var update = RepositoryClient.value
        update.messages = [.init(id: "tool", role: "assistant", text: "", tools: [
            .init(id: "edit", name: "edit", summary: "file", output: "", failed: false, status: "Running…")])]
        await client.emit(update)
        await client.change(.init(pullRequest: nil, root: "/tmp/repo", head: .init(kind: .value1, name: nil, oid: "abcdef0123456789"), dirty: true))
        update.messages[0].tools = [.init(id: "edit", name: "edit", summary: "file", output: "done", failed: false, status: "Completed")]
        await client.emit(update)
        try await eventually { WorkspaceLocation.repositoryLabel(replica.snapshot) == "detached abcdef01*" }
        let count = await client.calls
        update.messages[0].text = "Streaming prose does not invalidate Git state"
        await client.emit(update)
        await client.change(nil)
        update.watchGeneration = "resynchronized"
        await client.emit(update)
        try await eventually { replica.snapshot?.gitHead == nil }
        // Gives an unwanted resubscription time to show.
        try await Task.sleep(for: .milliseconds(350))
        #expect(await client.calls == count)
        replica.attach()
        try await eventually { await client.delivered.contains(count + 1) }
        try await eventually { replica.connectionState == .connected }
        #expect(replica.snapshot?.gitHead == nil)
        #expect(replica.connectionState == .connected)
        await client.change(nil, fail: true)
        replica.attach()
        try await eventually { await client.calls > count + 1 }
        try await eventually { replica.connectionState == .connected }
        #expect(replica.snapshot?.gitDirty == nil)
        #expect(replica.connectionState == .connected)
    }

    @Test func lateRepositoryResponseCannotPopulateAnotherSession() async throws {
        let client = RepositoryClient()
        await client.holdResponses()
        let replica = SessionReplica(sessions: [RepositoryClient.value], client: client)
        replica.attach()
        try await eventually { await client.calls == 1 }
        #expect(await client.calls == 1)
        replica.select("other-session")
        await client.release(1)
        try await eventually { await client.delivered == [1] }
        #expect(replica.selectedID == "other-session")
        #expect(replica.snapshot == nil)
        #expect(replica.connectionState == .disconnected)
    }

    @Test func staleResponseCannotRestorePullRequestAfterDirectoryChange() async throws {
        let client = RepositoryClient()
        await client.change(.init(
            pullRequest: .init(number: 55, url: "https://github.com/akonwi/kit/pull/55"),
            root: "/tmp/repo", head: .init(kind: .value0, name: "main", oid: nil), dirty: false))
        await client.holdResponses()
        let replica = SessionReplica(sessions: [RepositoryClient.value], client: client)
        replica.attach()
        defer { replica.detach() }
        try await eventually { await client.calls == 1 }
        // The session changes directory while a pull-request-bearing response
        // for the old cwd is still in flight.
        var moved = RepositoryClient.value
        moved.cwd = "/tmp/other"
        await client.emit(moved)
        try await eventually { replica.snapshot?.cwd == "/tmp/other" }
        try await eventually { await client.calls == 2 }
        await client.release(1)
        await client.release(2)
        try await eventually { await client.delivered == [1, 2] }
        #expect(replica.snapshot?.cwd == "/tmp/other")
        #expect(replica.snapshot?.pullRequestNumber == nil)
        #expect(replica.snapshot?.pullRequestURL == nil)
        #expect(WorkspaceLocation.repositoryLabel(replica.snapshot) == nil)
    }

    @Test func sameDirectorySnapshotDeliveriesPreservePullRequest() async throws {
        let client = RepositoryClient()
        await client.change(.init(
            pullRequest: .init(number: 7, url: "https://github.com/akonwi/kit/pull/7"),
            root: "/tmp/repo", head: .init(kind: .value0, name: "main", oid: nil), dirty: false))
        let replica = SessionReplica(sessions: [RepositoryClient.value], client: client)
        replica.attach()
        defer { replica.detach() }
        try await eventually { replica.snapshot?.pullRequestNumber == 7 }
        // Later responses stall so a merge bug cannot be hidden by a fast refresh.
        await client.holdResponses()
        var update = RepositoryClient.value
        update.messages = [.init(id: "note", role: "assistant", text: "Unrelated snapshot delivery", tools: [])]
        await client.emit(update)
        try await eventually { replica.snapshot?.pullRequestNumber == 7 }
        #expect(replica.snapshot?.pullRequestURL == "https://github.com/akonwi/kit/pull/7")
        #expect(WorkspaceLocation.repositoryLabel(replica.snapshot) == "main · PR #7")
    }

    @Test func pushSubscriptionStopsWithDetachmentWithoutPolling() async throws {
        let client = RepositoryClient()
        let replica = SessionReplica(sessions: [RepositoryClient.value], client: client)
        replica.attach()
        try await eventually { await client.calls == 1 }
        try await eventually { replica.snapshot?.gitHead == "main" }
        replica.detach()
        await client.change(.init(pullRequest: nil, root: "/tmp/repo", head: .init(kind: .value0, name: "late", oid: nil), dirty: true))
        try await eventually { await client.calls == 1 }
        #expect(await client.snapshotReads == 0)
        #expect(replica.snapshot?.gitHead == "main")
    }

    @Test func heldResponseAfterCwdRoundTripCannotResurrectOldPullRequest() async throws {
        let client = RepositoryClient()
        // The old-A read is computed while the pull request is still open, but
        // its delivery is held until after fresher reads have completed.
        await client.change(.init(
            pullRequest: .init(number: 55, url: "https://github.com/akonwi/kit/pull/55"),
            root: "/tmp/repo", head: .init(kind: .value0, name: "main", oid: nil), dirty: false))
        await client.holdResponses()
        let replica = SessionReplica(sessions: [RepositoryClient.value], client: client)
        replica.attach()
        defer { replica.detach() }
        try await eventually { replica.connectionState == .connected }
        try await eventually { await client.calls == 1 }
        // The pull request closes on the server, then the session's cwd
        // transitions away and back (A→B→A) without detaching.
        await client.change(.init(
            pullRequest: nil, root: "/tmp/repo", head: .init(kind: .value0, name: "main", oid: nil), dirty: false))
        var moved = RepositoryClient.value
        moved.cwd = "/tmp/other"
        await client.emit(moved)
        try await eventually { replica.snapshot?.cwd == "/tmp/other" }
        try await eventually { await client.calls == 2 }
        await client.emit(RepositoryClient.value)
        try await eventually { replica.snapshot?.cwd == "/tmp/repo" }
        try await eventually { await client.calls == 3 }
        // The old-A response lands before any fresher read could mask a
        // transient resurrect.
        await client.release(1)
        try await eventually { await client.delivered == [1] }
        #expect(replica.snapshot?.pullRequestNumber == nil)
        #expect(replica.snapshot?.pullRequestURL == nil)
        // And the settled state stays clean.
        await client.release(2)
        await client.release(3)
        try await eventually { await client.delivered == [1, 2, 3] }
        #expect(replica.snapshot?.cwd == "/tmp/repo")
        #expect(replica.snapshot?.pullRequestNumber == nil)
        #expect(replica.snapshot?.pullRequestURL == nil)
        #expect(WorkspaceLocation.repositoryLabel(replica.snapshot) == "main")
        #expect(WorkspaceLocation.pullRequestDestination(replica.snapshot) == nil)
    }

    @Test func detachedAndUnbornLabels() {
        var session = RepositoryClient.value
        session.gitHead = "new-branch"; session.gitHeadKind = "unborn"; session.gitDirty = true
        #expect(WorkspaceLocation.repositoryLabel(session) == "new-branch*")
        session.gitHead = "01234567"; session.gitHeadKind = "detached"; session.gitDirty = false
        #expect(WorkspaceLocation.repositoryLabel(session) == "detached 01234567")
    }

    @Test func pullRequestFollowsBranchHeadAndClearsWithIt() async throws {
        let client = RepositoryClient()
        let replica = SessionReplica(sessions: [RepositoryClient.value], client: client)
        replica.attach()
        defer { replica.detach() }
        try await eventually { WorkspaceLocation.repositoryLabel(replica.snapshot) == "main" }
        // A branch head with a pull request reaches the footer through the idle
        // poll alone — no model or activity event is emitted.
        await client.change(.init(
            pullRequest: .init(number: 123, url: "https://github.com/akonwi/kit/pull/123"),
            root: "/tmp/repo", head: .init(kind: .value0, name: "main", oid: nil), dirty: true))
        try await eventually { WorkspaceLocation.repositoryLabel(replica.snapshot) == "main* · PR #123" }
        #expect(WorkspaceLocation.repositoryLabel(replica.snapshot) == "main* · PR #123")
        #expect(WorkspaceLocation.pullRequestDestination(replica.snapshot)?.absoluteString == "https://github.com/akonwi/kit/pull/123")
        // Detaching the head clears the pull request affordance even if the
        // server still reports cached metadata.
        await client.change(.init(
            pullRequest: .init(number: 123, url: "https://github.com/akonwi/kit/pull/123"),
            root: "/tmp/repo", head: .init(kind: .value1, name: nil, oid: "abcdef0123456789"), dirty: false))
        try await eventually { WorkspaceLocation.repositoryLabel(replica.snapshot) == "detached abcdef01" }
        #expect(WorkspaceLocation.repositoryLabel(replica.snapshot) == "detached abcdef01")
        #expect(WorkspaceLocation.pullRequestDestination(replica.snapshot) == nil)
        #expect(replica.snapshot?.pullRequestNumber == nil)
        // Losing the repository clears everything.
        await client.change(nil)
        try await eventually { replica.snapshot?.gitHead == nil }
        #expect(replica.snapshot?.pullRequestNumber == nil)
        #expect(replica.snapshot?.pullRequestURL == nil)
    }
}
