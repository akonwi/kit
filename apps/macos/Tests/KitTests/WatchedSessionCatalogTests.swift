import Foundation
import Testing
@testable import Kit

@MainActor struct WatchedSessionCatalogTests {
    private actor Client: SessionCatalogWatchingClient, SessionActivityClient {
        nonisolated let serverID: String
        nonisolated let isDemo = false
        private(set) var requests: [String] = []
        private(set) var opens = 0
        private(set) var lists = 0
        private(set) var received = 0
        private(set) var cancelled: [Int] = []
        private var listing: [SessionExcerpt] = []
        private var hold = false
        private var listError: ClientError?
        private var held: CheckedContinuation<Void, Never>?
        private var streams: [Int: AsyncStream<SessionCatalogEvent>.Continuation] = [:]
        private var callbacks: [Int: @Sendable (SessionCatalogEvent) async -> Void] = [:]
        private var legacy: Bool

        init(_ server: String = "studio", legacy: Bool = false) {
            serverID = server
            self.legacy = legacy
        }

        func list(_ entries: [SessionExcerpt], hold: Bool = false) {
            listing = entries
            self.hold = hold
        }
        func failNextRead() { listError = .disconnected }
        func release() { held?.resume(); held = nil }
        func supportsFeed() { legacy = false }
        func send(_ event: SessionCatalogEvent, on connection: Int = 1) { streams[connection]?.yield(event) }
        func close(_ connection: Int) { streams[connection]?.finish() }
        func sendLate(_ event: SessionCatalogEvent, on connection: Int) async { await callbacks[connection]?(event) }

        func sessions() async throws -> [SessionExcerpt] {
            requests.append("list")
            lists += 1
            if let failure = listError { listError = nil; throw failure }
            let result = listing
            if hold {
                hold = false
                // Deliberately ignore cancellation to model an old reply
                // already on its way when a server is repointed.
                await withCheckedContinuation { held = $0 }
            }
            return result
        }
        func sessionActivity() async throws -> [String: SessionTabStatus] {
            requests.append("activity")
            return ["a": .running]
        }
        func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
        func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}

        func watchSessionCatalog(receive: @escaping @Sendable (SessionCatalogEvent) async -> Void) async throws {
            opens += 1
            requests.append("subscribe")
            let connection = opens
            if legacy { throw SessionCatalogNotServed() }
            let (stream, continuation) = AsyncStream<SessionCatalogEvent>.makeStream()
            streams[connection] = continuation
            callbacks[connection] = receive
            defer {
                if Task.isCancelled { cancelled.append(connection) }
                streams[connection] = nil
            }
            for await event in stream {
                await receive(event)
                received += 1
            }
            throw ClientError.disconnected
        }
    }

    private static func session(_ id: String, _ title: String, day: Int = 1) -> SessionExcerpt {
        SessionExcerpt(id: id, title: title, sourceTitle: "", model: "", thinking: "", workspace: "/work",
                       date: "2026-01-0\(day)T00:00:00Z", messages: [])
    }

    @Test func subscribesBeforeSnapshotAndDrainsDeltasWithoutListingOnSidebarTicks() async throws {
        let client = Client()
        let catalog = SessionCatalog(client: client, sidebarInterval: .zero)
        defer { catalog.disconnect() }
        await client.list([Self.session("a", "Before"), Self.session("b", "Remove")], hold: true)
        catalog.connect(instance: "one")
        catalog.connect(instance: "one")
        try await eventually { await client.opens == 1 }
        await catalog.refreshOnOpen()
        #expect(await client.requests == ["subscribe"])
        await client.send(.changed)
        try await eventually { await client.lists == 1 }
        await client.send(.created(Self.session("c", "Created", day: 2)))
        await client.send(.updated(Self.session("a", "After", day: 3)))
        await client.send(.updated(Self.session("a", "After", day: 3)))
        await client.send(.deleted("b"))
        await client.send(.deleted("b"))
        await client.release()
        try await eventually { await client.received == 6 }
        #expect(catalog.sessions.map(\.title) == ["After", "Created"])
        #expect(!catalog.wasDeleted("b"))
        catalog.recordCreated(Self.session("a", "Stale create reply"))
        #expect(catalog.sessions.first?.title == "After")

        for _ in 0..<3 { await catalog.refreshSidebar() }
        await catalog.refreshOnOpen()
        #expect(catalog.sidebarActivity == ["a": .running])
        #expect(await client.requests == ["subscribe", "list", "activity", "activity", "activity"])

        // Unlike a sidebar tick, an explicit reload still makes a read.
        await client.list([Self.session("a", "Before manual update")], hold: true)
        let manual = Task { await catalog.refresh() }
        try await eventually { await client.lists == 2 }
        await client.send(.updated(Self.session("a", "After manual update")))
        await client.release()
        await manual.value
        try await eventually { await client.received == 7 }
        #expect(catalog.sessions.map(\.title) == ["After manual update"])
        #expect(!catalog.wasDeleted("c"))
    }

    @Test func aGapAndReconnectEachReadOnceAndRetriesBackOff() async throws {
        let client = Client()
        let sleeper = ManualSleeper()
        let catalog = SessionCatalog(client: client, sleep: sleeper.sleep)
        defer { catalog.disconnect() }
        catalog.connect(instance: "one")
        try await eventually { await client.opens == 1 }
        await client.send(.changed)
        try await eventually { catalog.loaded }

        await client.list([Self.session("a", "Gap resync")])
        await client.send(.changed)
        try await eventually { catalog.sessions.first?.title == "Gap resync" }
        await client.close(1)
        try await sleeper.waitForSleeps(1)
        #expect(await client.requests == ["subscribe", "list", "list"])
        sleeper.elapse()
        try await eventually { await client.opens == 2 }
        await client.close(2)
        try await sleeper.waitForSleeps(2)
        #expect(sleeper.durations == [.seconds(1), .seconds(2)])
        sleeper.elapse()
        try await eventually { await client.opens == 3 }
        await client.list([Self.session("b", "Reconnect resync")])
        await client.send(.changed, on: 3)
        try await eventually { catalog.sessions.first?.title == "Reconnect resync" }
        #expect(await client.requests == ["subscribe", "list", "list", "subscribe", "subscribe", "list"])
        #expect(!catalog.wasDeleted("a"))
        catalog.disconnect()
        try await eventually { await client.cancelled == [3] }
    }

    @Test func aFailedBaselineRetriesOnTheSameFeedBeforeApplyingDeltas() async throws {
        let client = Client()
        let sleeper = ManualSleeper()
        let catalog = SessionCatalog(client: client, sleep: sleeper.sleep)
        defer { catalog.disconnect() }
        await client.failNextRead()
        catalog.connect(instance: "one")
        try await eventually { await client.opens == 1 }
        await client.send(.changed)
        await client.send(.updated(Self.session("a", "Delta")))
        try await sleeper.waitForSleeps(1)
        #expect(catalog.error != nil)
        #expect(!catalog.loaded)
        #expect(await client.received == 0)
        await catalog.refresh()
        #expect(await client.requests == ["subscribe", "list"])
        await client.list([Self.session("a", "Snapshot")])
        sleeper.elapse()
        try await eventually { await client.received == 2 }
        #expect(catalog.sessions.map(\.title) == ["Delta"])
        #expect(catalog.error == nil)
        #expect(await client.requests == ["subscribe", "list", "list"])
    }

    @Test func a404KeepsPollingButDoesNotReopenTheFeedUntilTheInstanceChanges() async throws {
        let client = Client(legacy: true)
        let catalog = SessionCatalog(client: client, sidebarInterval: .zero)
        defer { catalog.disconnect() }
        catalog.connect(instance: "old")
        try await eventually { catalog.loaded }
        await client.list([Self.session("a", "Poll result")])
        for _ in 0..<3 {
            catalog.connect(instance: "old")
            await catalog.refreshSidebar()
        }
        #expect(catalog.sessions.map(\.title) == ["Poll result"])
        #expect(await client.opens == 1)
        #expect(await client.lists == 4)

        catalog.disconnect()
        catalog.connect(instance: "old")
        try await eventually { await client.lists == 5 }
        #expect(await client.opens == 1)

        await client.supportsFeed()
        catalog.connect(instance: "new")
        try await eventually { await client.opens == 2 }
        #expect(await client.lists == 5)
        await client.send(.changed, on: 2)
        try await eventually { await client.received == 1 }
        #expect(await client.lists == 6)
    }

    @Test func repointingAndRetiringFenceOldRepliesAndDoNotAffectAnotherServer() async throws {
        let studio = Client("studio")
        let other = Client("other")
        let identity = ServerIdentity(id: "server_" + String(repeating: "a", count: 32), instance: "one",
                                      kitVersion: "0.48.0", protocolVersion: kitWireVersion, machine: "test", home: "/tmp")
        actor Checks { var count = 0; func add() { count += 1 } }
        let checks = Checks()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let server = ServerConnection(client: ServerClient(serverID: "studio", connector: .home(home)), catalogClient: studio) {
            await checks.add()
            return identity
        }
        let otherCatalog = SessionCatalog(client: other)
        defer { server.retire(); otherCatalog.disconnect() }
        server.start()
        otherCatalog.connect(instance: "one")
        try await eventually { await studio.opens == 1 }
        try await eventually { await other.opens == 1 }
        await studio.list([Self.session("a", "Old route")], hold: true)
        await other.list([Self.session("a", "Other server")])
        await studio.send(.changed)
        await other.send(.changed)
        try await eventually { await studio.lists == 1 }
        try await eventually { otherCatalog.loaded }

        server.checkNow()
        try await eventually { await checks.count == 2 }
        #expect(await studio.opens == 1)
        server.repoint(to: .home(home.appendingPathComponent("repointed")))
        await studio.list([Self.session("a", "New route")])
        try await eventually { await studio.opens == 2 }
        #expect(server.catalog.sessions.isEmpty)
        await studio.send(.changed, on: 2)
        try await eventually { server.catalog.sessions.first?.title == "New route" }
        await studio.sendLate(.deleted("a"), on: 1)
        await studio.release()
        try await eventually { await studio.cancelled.contains(1) }
        #expect(server.catalog.sessions.map(\.title) == ["New route"])
        #expect(otherCatalog.sessions.map(\.title) == ["Other server"])
        server.retire()
        try await eventually { await studio.cancelled == [1, 2] }
        #expect(await other.cancelled.isEmpty)
    }
}
