import Foundation
import KitClient
import Testing
@testable import Kit

@MainActor struct WatchedSessionsStoreTests {
    private actor Clock {
        private var timers: [Duration: [UUID: AsyncStream<Void>.Continuation]] = [:]
        func wait(_ delay: Duration) async throws {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            let id = UUID()
            timers[delay, default: [:]][id] = continuation
            defer { timers[delay]?[id] = nil }
            for await _ in stream { break }
            try Task.checkCancellation()
        }
        func pending(_ delay: Duration) -> Int { timers[delay, default: [:]].count }
        func advance(_ delay: Duration) { timers.removeValue(forKey: delay)?.values.forEach { $0.finish() } }
    }

    private actor Network: SessionsNetwork, SessionCatalogWatchingClient {
        enum Support { case both, noDetail, noFeed }
        nonisolated let serverID = "studio"
        nonisolated let isDemo = false
        let support: Support
        private(set) var requests: [String] = []
        private(set) var subscriptions = 0
        private(set) var deliveries = 0
        private(set) var cancelled = 0
        private var routes: [Int: AsyncStream<SessionCatalogEvent>.Continuation] = [:]
        private var callbacks: [Int: @Sendable (SessionCatalogEvent) async -> Void] = [:]
        private var summary: [SessionExcerpt] = []
        private var detail: [String: SessionAttentionActivity] = [:]
        private var gate: CheckedContinuation<Void, Never>?
        private var hold = false
        private var isHeld: Bool { gate != nil }

        init(_ support: Support = .both) { self.support = support }
        func update(_ summary: [SessionExcerpt], hold: Bool = false) { self.summary = summary; self.hold = hold }
        func release() { gate?.resume(); gate = nil }
        func held() -> Bool { isHeld }
        func setDetail(_ detail: [String: SessionAttentionActivity]) { self.detail = detail }
        func send(_ event: SessionCatalogEvent, on route: Int = 1) { routes[route]?.yield(event) }
        func close(_ route: Int) { routes[route]?.finish() }
        func late(_ event: SessionCatalogEvent, on route: Int) async { await callbacks[route]?(event) }

        nonisolated func catalog(on server: SavedServer) -> (any SessionCatalogWatchingClient)? { self }
        nonisolated func client(for server: SavedServer) -> any SessionService { fatalError("not used by the catalog") }
        func sessionsByAttention(on server: SavedServer) async throws -> AttentionListing {
            requests.append("full")
            return .ordered(summary.map { .init(session: $0, status: .idle) })
        }
        func activity(on server: SavedServer) async throws -> [String: SessionTabStatus] { [:] }
        func attentionDetail(on server: SavedServer) async throws -> [String: SessionAttentionActivity] {
            requests.append("attention")
            if support == .noDetail { throw SessionActivityDetailNotServed() }
            return detail
        }
        func snapshot(_ id: String, on server: SavedServer) async throws -> SessionExcerpt { try await snapshot(id) }
        func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
        func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
        func sessions() async throws -> [SessionExcerpt] {
            requests.append("snapshot")
            let answer = summary
            if hold {
                hold = false
                await withCheckedContinuation { gate = $0 }
            }
            return answer
        }
        func watchSessionCatalog(receive: @escaping @Sendable (SessionCatalogEvent) async -> Void) async throws {
            requests.append("subscribe")
            subscriptions += 1
            if support == .noFeed { throw SessionCatalogNotServed() }
            let number = subscriptions
            let (stream, continuation) = AsyncStream<SessionCatalogEvent>.makeStream()
            routes[number] = continuation
            callbacks[number] = receive
            defer {
                if Task.isCancelled { cancelled += 1 }
                routes[number] = nil
            }
            for await event in stream {
                await receive(event)
                deliveries += 1
            }
            throw ClientError.disconnected
        }
    }

    private let studio = SavedServer(name: "studio", kind: .url, address: "https://studio.example")
    private let tick = Duration.seconds(10)

    private func store(_ network: Network) -> SessionsStore {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        return SessionsStore(network: network, seen: SeenSessions(defaults: defaults), drafts: SessionDrafts(defaults: defaults))
    }

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for the catalog")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func healthyTicksOnlyReadAttentionAndPreserveAttentionOrderAndFinishedReplies() async throws {
        let network = Network(), clock = Clock(), store = store(network)
        defer { store.stopFeeds() }
        let a = SessionTesting.session("a", at: 100), b = SessionTesting.session("b", at: 200)
        let c = SessionTesting.session("c", at: 300)
        let first = Date(timeIntervalSince1970: 100), next = first.addingTimeInterval(1)
        await network.update([a, b, c], hold: true)
        await network.setDetail(["a": .init(status: .awaitingResponse, waitingSince: first),
                                 "b": .init(status: .awaitingResponse, waitingSince: next), "c": .init(status: .running)])
        store.configureFeeds([studio], sleep: clock.wait)
        store.configureFeeds([studio], sleep: clock.wait)
        try await until { await network.subscriptions == 1 }
        #expect(await network.requests == ["attention", "subscribe"])
        await network.send(.changed)
        try await until { await network.held() }
        var updated = a
        updated.title = "Renamed"
        await network.send(.updated(updated))
        await network.send(.updated(updated))
        await network.release()
        try await until { await network.deliveries == 3 }
        #expect(store.rows.map(\.session.title) == ["Renamed", b.title, c.title])
        #expect(store.sections(.all).waiting.map(\.session.id) == ["a", "b"])

        await network.setDetail(["a": .init(status: .awaitingResponse, waitingSince: next.addingTimeInterval(1)),
                                 "b": .init(status: .awaitingResponse, waitingSince: next)])
        for count in 4...6 {
            try await until { await clock.pending(tick) == 1 }
            await clock.advance(tick)
            try await until { await network.requests.count == count }
        }
        try await until { store.rows.first?.session.id == "b" && store.rows.last?.finishedAt != nil }
        #expect(await network.requests == ["attention", "subscribe", "snapshot", "attention", "attention", "attention"])
        #expect(store.rows.last?.unseen == true)
    }

    @Test(arguments: [false, true])
    func missingEitherCapabilityKeepsFullListPolling(serveDetail: Bool) async throws {
        let network = Network(serveDetail ? .noFeed : .noDetail), clock = Clock(), store = store(network)
        defer { store.stopFeeds() }
        await network.update([SessionTesting.session("a")])
        store.configureFeeds([studio], sleep: clock.wait)
        try await until { store.loaded }
        try await until { await clock.pending(tick) == 1 }
        await clock.advance(tick)
        let want = serveDetail ? ["attention", "subscribe", "full", "full"] : ["attention", "full", "full"]
        try await until { await network.requests == want }
        #expect(store.rows.map(\.session.id) == ["a"])
    }

    @Test func gapsAndReconnectReadAgainButCatalogRemovalDoesNotConfirmDeletion() async throws {
        let network = Network(), clock = Clock(), store = store(network)
        defer { store.stopFeeds() }
        let id = SessionIdentity(server: studio.name, session: "a")
        await network.update([SessionTesting.session("a")])
        store.configureFeeds([studio], sleep: clock.wait)
        try await until { await network.subscriptions == 1 }
        await network.send(.changed)
        try await until { store.rows.count == 1 }
        store.drafts.save("keep my draft", for: id)
        await network.send(.deleted("a"))
        try await until { store.rows.isEmpty }
        #expect(!store.wasDeleted(id))
        #expect(store.drafts.text(for: id) == "keep my draft")
        await network.update([SessionTesting.session("b")])
        await network.send(.changed)
        try await until { store.rows.first?.session.id == "b" }
        await network.close(1)
        try await until { await clock.pending(.seconds(1)) == 1 }
        await clock.advance(.seconds(1))
        try await until { await network.subscriptions == 2 }
        await network.update([SessionTesting.session("c")])
        await network.send(.changed, on: 2)
        try await until { store.rows.first?.session.id == "c" }
        #expect(await network.requests == ["attention", "subscribe", "snapshot", "snapshot", "subscribe", "snapshot"])
        store.sessionsDeleted(["a"], on: studio)
        #expect(store.wasDeleted(id))
        #expect(store.drafts.text(for: id).isEmpty)
    }

    @Test func repointingFencesAnOldSnapshotAndCallbackAndStoppingCancelsTheFeed() async throws {
        let network = Network(), clock = Clock(), store = store(network)
        defer { store.stopFeeds() }
        let replacement = SavedServer(name: studio.name, kind: .url, address: "https://elsewhere.example")
        await network.update([SessionTesting.session("old")], hold: true)
        store.configureFeeds([studio], sleep: clock.wait)
        try await until { await network.subscriptions == 1 }
        await network.send(.changed)
        try await until { await network.held() }
        store.configureFeeds([replacement], sleep: clock.wait)
        try await until { await network.subscriptions == 2 }
        await network.update([SessionTesting.session("new")])
        await network.send(.changed, on: 2)
        try await until { store.rows.first?.session.id == "new" }
        await network.late(.deleted("new"), on: 1)
        await network.release()
        try await until { await network.cancelled == 1 }
        #expect(store.rows.map(\.session.id) == ["new"])
        store.stopFeeds()
        try await until { await network.cancelled == 2 }
    }
}
