import Foundation
import struct OpenAPIRuntime.ServerSentEvent
import Testing
@testable import Kit

private let deletedA = "session_" + String(repeating: "a", count: 32)
private let deletedB = "session_" + String(repeating: "b", count: 32)
private let keptC = "session_" + String(repeating: "c", count: 32)

private func deletedRecord(_ id: String) -> String {
    "event: session.deleted\ndata: {\"sessionId\":\"" + id + "\"}\n\n"
}

/// What a server answers on one port: the event stream, then a lookup.
private struct DeletionScript {
    var streamStatus = 200
    var streamType = "text/event-stream; charset=utf-8"
    var stream = ": connected\n\n"
    var lookupStatus = 200
    var lookup = #"{"deleted":[]}"#
}

private func deletionScript(_ port: Int) -> DeletionScript {
    switch port {
    // Proves A deleted while unsubscribed, then B deleted live.
    case 19301: DeletionScript(stream: ": connected\n\n" + deletedRecord(deletedB), lookup: #"{"deleted":[""# + deletedA + #""]}"#)
    // An older server's unrouted 404.
    case 19302: DeletionScript(streamStatus: 404, streamType: "text/plain", stream: "404 page not found\n")
    // The lookup fails, after a record arrived on the stream.
    case 19303: DeletionScript(stream: deletedRecord(deletedB), lookupStatus: 503,
                               lookup: #"{"error":{"code":"unavailable","message":"unavailable"}}"#)
    // The lookup names a session it wasn't asked about.
    case 19304: DeletionScript(lookup: #"{"deleted":[""# + deletedB + #""]}"#)
    // A malformed record.
    default: DeletionScript(stream: "event: session.deleted\ndata: {\"sessionId\":\"nope\"}\n\n")
    }
}

/// Records the lookups a server was asked, by port.
private final class LookupLog: @unchecked Sendable {
    static let shared = LookupLog()
    private let lock = NSLock()
    private var asked: [Int: [[String]]] = [:]
    func record(_ port: Int, _ ids: [String]) { lock.withLock { asked[port, default: []].append(ids) } }
    func asked(_ port: Int) -> [[String]] { lock.withLock { asked[port] ?? [] } }
}

private final class DeletionResponse: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let script = deletionScript(url.port!)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test")
        #expect(request.value(forHTTPHeaderField: "X-Kit-Protocol-Version") == String(kitWireVersion))
        let status: Int, type: String, body: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/v1/events"):
            (status, type, body) = (script.streamStatus, script.streamType, script.stream)
        case ("POST", "/v1/session-deletions/lookup"):
            let data = request.httpBodyStream.map(Self.read) ?? request.httpBody ?? Data()
            struct Input: Decodable { let sessionIds: [String] }
            LookupLog.shared.record(url.port!, (try? JSONDecoder().decode(Input.self, from: data))?.sessionIds ?? [])
            (status, type, body) = (script.lookupStatus, "application/json", script.lookup)
        default:
            (status, type, body) = (418, "text/plain", "")
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": type])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private actor Reported {
    var batches: [[String]] = []
    func add(_ ids: [String]) { batches.append(ids) }
}

private func deletionClient(_ port: Int) throws -> HTTPClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DeletionResponse.self]
    return try HTTPClient(endpoint: URL(string: "http://127.0.0.1:\(port)")!, token: "test", instance: "server",
                          serverID: "test", configuration: configuration)
}

struct SessionDeletionTransportEventTests {
    @Test func aConnectionLooksUpWhatItMissedThenFollowsLiveDeletions() async throws {
        let reported = Reported()
        do {
            try await deletionClient(19301).watchSessionDeletions(known: { [deletedA, keptC, deletedA, "not-a-session"] }) {
                await reported.add($0)
            }
            Issue.record("A connection that ends should throw")
        } catch ClientError.disconnected {}
        #expect(await reported.batches == [[deletedA], [deletedB]])
        #expect(LookupLog.shared.asked(19301) == [[deletedA, keptC]])
    }

    @Test func anOlderServerDoesNotServeDeletions() async throws {
        await #expect(throws: SessionDeletionsNotServed.self) {
            try await deletionClient(19302).watchSessionDeletions(known: { [deletedA] }) { _ in }
        }
    }

    @Test func aFailedLookupReportsNothing() async throws {
        let reported = Reported()
        do {
            try await deletionClient(19303).watchSessionDeletions(known: { [deletedA] }) { await reported.add($0) }
            Issue.record("A failed lookup should end the connection")
        } catch ClientError.http(let status) { #expect(status == 503) }
        #expect(await reported.batches.isEmpty)
    }

    @Test func aLookupNamingAnotherSessionIsRejected() async throws {
        let reported = Reported()
        await #expect(throws: ClientError.self) {
            try await deletionClient(19304).watchSessionDeletions(known: { [deletedA] }) { await reported.add($0) }
        }
        #expect(await reported.batches.isEmpty)
    }

    @Test func aMalformedRecordIsRejected() async throws {
        await #expect(throws: ClientError.self) {
            try await deletionClient(19305).watchSessionDeletions(known: { [] }) { _ in }
        }
    }
}

/// Scripted connections for `SessionDeletionWatch.run`.
private actor ScriptedWatching: SessionDeletionWatchingClient {
    nonisolated let serverID = "test"
    nonisolated let isDemo = false
    enum Step { case report([String]), fail(any Error) }
    private var connections: [[Step]]
    private(set) var asked: [[String]] = []
    init(_ connections: [[Step]]) { self.connections = connections }
    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
    func watchSessionDeletions(known: @escaping @Sendable () async -> [String],
                               deleted: @escaping @Sendable ([String]) async -> Void) async throws {
        guard !connections.isEmpty else { throw SessionDeletionsNotServed() }
        let steps = connections.removeFirst()
        asked.append(await known())
        for step in steps {
            switch step {
            case .report(let ids): await deleted(ids)
            case .fail(let error): throw error
            }
        }
        throw ClientError.disconnected
    }
}

struct SessionDeletionWatchTests {
    @Test func reconnectsAfterTransientEndsAndStopsForAnOlderServer() async {
        let client = ScriptedWatching([[.report([deletedA])], [.fail(ClientError.http(503))], [.report([deletedA, deletedB])]])
        let reported = Reported()
        let ending = await SessionDeletionWatch.run(client: client, known: { [deletedA, deletedB] },
                                                    deleted: { await reported.add($0) }, floor: .milliseconds(1))
        #expect(ending == .notServed)
        // A duplicate is reported again; letting go is idempotent.
        #expect(await reported.batches == [[deletedA], [deletedA, deletedB]])
        #expect(await client.asked.count == 3)
    }

    @Test func aRefusedWatchStops() async {
        let client = ScriptedWatching([[.fail(ClientError.http(401))], [.report([deletedA])]])
        let reported = Reported()
        let ending = await SessionDeletionWatch.run(client: client, known: { [] }, deleted: { await reported.add($0) },
                                                    floor: .milliseconds(1))
        #expect(ending == .refused)
        #expect(await reported.batches.isEmpty)
    }

    @Test func recordsAreStrict() throws {
        #expect(try SessionDeletionRecords.decode(ServerSentEvent()) == nil)
        #expect(try SessionDeletionRecords.decode(ServerSentEvent(event: "session.deleted", data: #"{"sessionId":""# + deletedA + #""}"#)) == deletedA)
        #expect(throws: ClientError.self) { try SessionDeletionRecords.decode(ServerSentEvent(event: "session.created", data: #"{"sessionId":""# + deletedA + #""}"#)) }
        #expect(throws: ClientError.self) { try SessionDeletionRecords.decode(ServerSentEvent(id: "1", event: "session.deleted", data: #"{"sessionId":""# + deletedA + #""}"#)) }
        // A member the record doesn't declare is ignored (ADR 0095).
        #expect(try SessionDeletionRecords.decode(ServerSentEvent(event: "session.deleted", data: #"{"sessionId":""# + deletedA + #"","extra":1}"#)) == deletedA)
        #expect(throws: ClientError.self) { try SessionDeletionRecords.validated([deletedA, deletedA], asked: [deletedA]) }
        #expect(throws: ClientError.self) { try SessionDeletionRecords.validated([deletedB], asked: [deletedA]) }
        #expect(try SessionDeletionRecords.validated([deletedA], asked: [deletedA, deletedB]) == [deletedA])
        let many = (0..<300).map { "session_" + String(format: "%032x", $0) }
        #expect(SessionDeletionRecords.batches(many + many + ["temp"]).map(\.count) == [256, 44])
    }

    @Test func aFenceDiscardsWorkBegunBeforeDeletionsItForgot() {
        var fence = DeletionFence(capacity: 2)
        let before = fence.mark
        let first = fence.record(deletedA), again = fence.record(deletedA)
        #expect(first && !again)
        #expect(fence.covers(before))
        #expect(fence.contains(deletedA))
        let middle = fence.mark
        fence.record(deletedB)
        fence.record(keptC)
        // A was forgotten, so work begun before it can't be filtered.
        #expect(!fence.contains(deletedA))
        #expect(!fence.covers(before))
        #expect(fence.covers(middle))
        #expect(fence.contains(deletedB) && fence.contains(keptC))
    }

    /// A fence reset for another server forgets its deletions, and no work
    /// begun before the reset is covered by it.
    @Test func aResetFenceCoversNoEarlierMark() {
        var fence = DeletionFence()
        fence.record(deletedA)
        let before = fence.mark
        fence.reset()
        #expect(!fence.contains(deletedA))
        #expect(!fence.covers(before))
        #expect(fence.covers(fence.mark))
        #expect(!DeletionFence().covers(DeletionFence().mark))
    }
}

@MainActor struct SessionDeletionNoticeTests {
    private actor Catalog: SessionClient {
        nonisolated let serverID: String
        nonisolated let isDemo = false
        var listed: [SessionExcerpt]
        var hold: CheckedContinuation<Void, Never>?
        var holding = false
        init(_ server: String, _ sessions: [SessionExcerpt]) { serverID = server; listed = sessions }
        func sessions() async throws -> [SessionExcerpt] {
            if holding { await withCheckedContinuation { hold = $0 } }
            return listed
        }
        func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
        func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
        func holdNext() { holding = true }
        func isHeld() -> Bool { hold != nil }
        func release() { holding = false; hold?.resume(); hold = nil }
    }

    private static func session(_ id: String, temporary: Bool = false) -> SessionExcerpt {
        var value = SessionExcerpt(id: id, title: id, sourceTitle: "Test", model: "m", thinking: "high", workspace: "Test",
                                   date: "", messages: [])
        value.isTemporary = temporary
        return value
    }

    private final class Posted: @unchecked Sendable {
        var identities: [SessionIdentity] = []
    }

    private func observeDeletions() -> (Posted, any NSObjectProtocol) {
        let posted = Posted()
        let observer = NotificationCenter.default.addObserver(forName: .kitSessionDeleted, object: nil, queue: nil) { note in
            if let identity = note.object as? SessionIdentity { posted.identities.append(identity) }
        }
        return (posted, observer)
    }

    @Test func aNoticeLetsGoOfItsServersSessionOnly() async {
        let studio = Catalog("studio", [Self.session(deletedA), Self.session(keptC)])
        let connection = ServerConnection(client: ServerClient(serverID: "studio", connector: .home(path: "/tmp/kit-test-studio")),
                                          catalogClient: studio) { throw ClientError.noDaemon }
        await connection.catalog.load()
        let (posted, observer) = observeDeletions()
        defer { NotificationCenter.default.removeObserver(observer) }

        connection.sessionsDeleted([deletedA], route: connection.route)
        connection.sessionsDeleted([deletedA], route: connection.route)
        #expect(connection.catalog.sessions.map(\.id) == [keptC])
        #expect(connection.catalog.wasDeleted(deletedA))
        #expect(posted.identities == [SessionIdentity(server: "studio", session: deletedA),
                                      SessionIdentity(server: "studio", session: deletedA)])
    }

    @Test func aNoticeFromAnEarlierRouteIsIgnored() async {
        let studio = Catalog("studio", [Self.session(deletedA)])
        let connection = ServerConnection(client: ServerClient(serverID: "studio", connector: .home(path: "/tmp/kit-test-old")),
                                          catalogClient: studio) { throw ClientError.noDaemon }
        let earlier = connection.route
        connection.repoint(to: .home(path: "/tmp/kit-test-new"))
        await connection.catalog.load()
        let (posted, observer) = observeDeletions()
        defer { NotificationCenter.default.removeObserver(observer) }

        connection.sessionsDeleted([deletedA], route: earlier)
        #expect(connection.catalog.sessions.map(\.id) == [deletedA])
        #expect(posted.identities.isEmpty)
    }

    @Test func aListReadDuringADeletionLeavesItOut() async {
        let studio = Catalog("studio", [Self.session(deletedA), Self.session(keptC)])
        let catalog = SessionCatalog(client: studio)
        await studio.holdNext()
        let load = Task { await catalog.load() }
        while !(await studio.isHeld()) { await Task.yield() }
        catalog.sessionDeleted(SessionIdentity(server: "studio", session: deletedA))
        await studio.release()
        await load.value
        #expect(catalog.sessions.map(\.id) == [keptC])
    }

    /// A tab's server pointed at another home forgets the old home's
    /// deletions, and a list read from the old home meanwhile is dropped.
    @Test func aRepointedReplicaForgetsTheOldHomesDeletions() async {
        let studio = Catalog("studio", [Self.session(deletedA), Self.session(keptC)])
        let replica = SessionReplica(sessions: [], client: studio)
        replica.sessionDeleted(SessionIdentity(server: "studio", session: deletedA))
        await replica.refreshSessions()
        #expect(replica.sessions.map(\.id) == [keptC])

        await studio.holdNext()
        let stale = Task { await replica.refreshSessions() }
        while !(await studio.isHeld()) { await Task.yield() }
        replica.serverRepointed()
        await studio.release()
        await stale.value
        #expect(replica.sessions.map(\.id) == [keptC])

        await replica.refreshSessions()
        #expect(replica.sessions.map(\.id) == [deletedA, keptC])
    }

    @Test func theServerIsAskedAboutListedAndRestoredPersistentSessions() async {
        let studio = Catalog("studio", [Self.session(deletedA), Self.session(keptC, temporary: true)])
        let connection = ServerConnection(client: ServerClient(serverID: "studio", connector: .home(path: "/tmp/kit-test-studio")),
                                          catalogClient: studio) { throw ClientError.noDaemon }
        connection.knownSessions = { [deletedB] }
        await connection.catalog.load()
        #expect(connection.catalog.persistentSessionIDs + connection.knownSessions() == [deletedA, deletedB])
    }

    @Test func restorationForgetsADeletedSessionOnItsServer() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = WindowRestorationStore(url: url)
        let deleted = SessionIdentity(server: "studio", session: deletedA)
        let elsewhere = SessionIdentity(server: "vps", session: deletedA)
        let kept = SessionIdentity(server: "studio", session: keptC)
        let lone = UUID()
        store.update(.init(id: UUID(), sessions: [deleted, elsewhere, kept], selected: deleted, titles: [deleted: "Docs", kept: "API"]))
        store.update(.init(id: lone, sessions: [SessionIdentity(server: "studio", session: deletedB)], selected: nil))
        store.forget(deleted)
        store.forget(SessionIdentity(server: "studio", session: deletedB))
        #expect(store.sessions == [elsewhere, kept])
        #expect(store.windows.first?.titles == [kept: "API"])
        #expect(store.window(lone) == nil)
        #expect(WindowRestorationStore(url: url).sessions == [elsewhere, kept])
    }
}
