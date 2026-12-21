import Foundation
import KitClient
import Synchronization
import Testing

private let sessionID = "session_" + String(repeating: "a", count: 32)
private let recordLimit = 256 * 1024

private func record(_ name: String, _ payload: String) -> String {
    "event: \(name)\ndata: \(payload)\n\n"
}

private let catalogEvent = record("session.catalog.changed", #"{"kind":"session.catalog.changed"}"#)
private let deletionEvent = record("session.deleted", #"{"kind":"session.deleted","sessionId":"\#(sessionID)"}"#)

private func sessionRecord(_ kind: String, title: String, cwd: String = "/work", id: String = sessionID, temporary: Bool = false) -> String {
    record(kind, #"{"kind":"\#(kind)","session":{"id":"\#(id)","temporary":\#(temporary),"name":"\#(title)","cwd":"\#(cwd)","model":"provider/model","thinkingLevel":"medium","configurationRevision":3,"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:01Z","future":true}}"#)
}

private func paddedChange(overLimit: Bool) -> String {
    let bytes = recordLimit + (overLimit ? 1 : 0)
    let padding = String(repeating: " ", count: bytes - catalogEvent.utf8.count + 1)
    return String(catalogEvent.dropLast(2)) + padding + "\n\n"
}

private enum CatalogReply: Int {
    case events = 19321, openStream, comments, missingKind, duplicateKind, unknownKind, mismatchedName, missingSession,
         invalidSession, invalidUpsertID, temporarySession, invalidDeletion, deltaBeforeInitial, cursor, multiline, truncated, atBound, oversized,
         wrongContentType, olderServer, unavailable

    var response: (status: Int, contentType: String, body: String) {
        switch self {
        case .events, .openStream:
            (200, "text/event-stream", catalogEvent + ": heartbeat\r\n\r\n" +
             sessionRecord("session.created", title: "First") + sessionRecord("session.updated", title: "Renamed") + deletionEvent +
             record("session.catalog.changed", #"{"kind":"session.catalog.changed","future":1}"#))
        case .comments: (200, "text/event-stream", ": heartbeat\n\n")
        case .missingKind: (200, "text/event-stream", record("session.catalog.changed", "{}"))
        case .duplicateKind:
            (200, "text/event-stream", record("session.catalog.changed", #"{"kind":"session.created","kind":"session.catalog.changed"}"#))
        case .unknownKind: (200, "text/event-stream", record("session.other", #"{"kind":"session.other"}"#))
        case .mismatchedName: (200, "text/event-stream", record("session.updated", #"{"kind":"session.catalog.changed"}"#))
        case .missingSession: (200, "text/event-stream", catalogEvent + record("session.created", #"{"kind":"session.created"}"#))
        case .invalidSession: (200, "text/event-stream", catalogEvent + sessionRecord("session.updated", title: "Bad", cwd: "relative"))
        case .invalidUpsertID: (200, "text/event-stream", catalogEvent + sessionRecord("session.created", title: "Bad", id: "not-a-session"))
        case .temporarySession: (200, "text/event-stream", catalogEvent + sessionRecord("session.updated", title: "Temporary", temporary: true))
        case .invalidDeletion:
            (200, "text/event-stream", catalogEvent + record("session.deleted", #"{"kind":"session.deleted","sessionId":"not-a-session"}"#))
        case .deltaBeforeInitial: (200, "text/event-stream", deletionEvent)
        case .cursor: (200, "text/event-stream", "id: 1\n" + catalogEvent)
        case .multiline: (200, "text/event-stream", "event: session.catalog.changed\ndata: {\ndata: \"kind\":\"session.catalog.changed\"}\n\n")
        case .truncated: (200, "text/event-stream", String(catalogEvent.dropLast()))
        case .atBound, .oversized:
            // The terminating blank line does not count toward the field-line bound.
            (200, "text/event-stream", paddedChange(overLimit: self == .oversized))
        case .wrongContentType: (200, "application/json", #"{"kind":"session.catalog.changed"}"#)
        case .olderServer: (404, "text/plain", "404 page not found\n")
        case .unavailable: (503, "application/json", #"{"error":{"code":"unavailable","message":"unavailable"}}"#)
        }
    }

    func connect() throws -> any SessionCatalogWatchingClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogURLProtocol.self]
        return try HTTPClient(endpoint: URL(string: "http://127.0.0.1:\(rawValue)")!, token: "test", instance: "server",
                              serverID: "test", configuration: configuration, requestTimeout: 5)
    }
}

private final class CatalogURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        #expect(request.httpMethod == "GET")
        #expect(url.path == "/v1/session-catalog/events")
        #expect(url.query == nil)
        #expect(request.value(forHTTPHeaderField: "Accept")?.contains("text/event-stream") == true)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test")
        #expect(request.value(forHTTPHeaderField: "X-Kit-Instance-ID") == "server")
        #expect(request.value(forHTTPHeaderField: "X-Kit-Protocol-Version") == String(kitWireVersion))
        #expect(request.value(forHTTPHeaderField: "Last-Event-ID") == nil)
        let script = CatalogReply(rawValue: url.port!)!
        let reply = script.response
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil,
            headerFields: ["Content-Type": reply.contentType])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        if script != .openStream { client?.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() {}
}

struct SessionCatalogEventTests {
    @Test func eachConnectionDeliversInitialChangeAndOrderedDeltas() async throws {
        let client = try CatalogReply.events.connect()
        for _ in 0..<2 {
            let received = Mutex<[SessionCatalogEvent]>([])
            do {
                try await client.watchSessionCatalog { event in received.withLock { $0.append(event) } }
                Issue.record("Expected the stream to end with a disconnect")
            } catch ClientError.disconnected {}
            let events = received.withLock { $0 }
            guard events.count == 5, case .created(let created) = events[1], case .updated(let updated) = events[2] else {
                Issue.record("Expected a baseline, creation, update, deletion and reload in order; got \(events)")
                return
            }
            #expect(events[0] == .changed)
            #expect(created.id == sessionID)
            #expect(created.title == "First")
            #expect(updated.id == sessionID)
            #expect(updated.title == "Renamed")
            #expect(updated.cwd == "/work")
            #expect(updated.model == "provider/model")
            #expect(updated.configurationRevision == 3)
            #expect(events[3] == .deleted(sessionID))
            #expect(events[4] == .changed)
        }
    }

    @Test func aHeartbeatAloneDoesNotInvalidate() async throws {
        do {
            try await CatalogReply.comments.connect().watchSessionCatalog { _ in Issue.record("Expected no invalidation") }
            Issue.record("Expected the stream to end with a disconnect")
        } catch ClientError.disconnected {}
    }

    @Test(arguments: [CatalogReply.missingKind, .duplicateKind, .unknownKind, .mismatchedName, .missingSession,
                      .invalidSession, .invalidUpsertID, .temporarySession, .invalidDeletion, .deltaBeforeInitial, .cursor,
                      .multiline, .truncated, .wrongContentType])
    fileprivate func rejectsBadResponses(_ reply: CatalogReply) async throws {
        let received = Mutex<[SessionCatalogEvent]>([])
        do {
            try await reply.connect().watchSessionCatalog { event in received.withLock { $0.append(event) } }
            Issue.record("Expected invalidPayload")
        } catch ClientError.invalidPayload {}
        let deliveredBaseline = [CatalogReply.missingSession, .invalidSession, .invalidUpsertID, .temporarySession, .invalidDeletion].contains(reply)
        #expect(received.withLock { $0 } == (deliveredBaseline ? [.changed] : []))
    }

    @Test func acceptsARecordAtTheStreamBound() async throws {
        let received = Mutex<[SessionCatalogEvent]>([])
        do {
            try await CatalogReply.atBound.connect().watchSessionCatalog { event in received.withLock { $0.append(event) } }
            Issue.record("Expected the stream to end with a disconnect")
        } catch ClientError.disconnected {}
        #expect(received.withLock { $0 } == [.changed])
    }

    @Test func enforcesTheStreamRecordBound() async throws {
        do {
            try await CatalogReply.oversized.connect().watchSessionCatalog { _ in Issue.record("Expected no invalidation") }
            Issue.record("Expected oversized")
        } catch ClientError.oversized {}
    }

    @Test func distinguishesAnOlderServerFromAServiceFailure() async throws {
        await #expect(throws: SessionCatalogNotServed.self) {
            try await CatalogReply.olderServer.connect().watchSessionCatalog { _ in Issue.record("Expected no invalidation") }
        }
        do {
            try await CatalogReply.unavailable.connect().watchSessionCatalog { _ in Issue.record("Expected no invalidation") }
            Issue.record("Expected HTTP 503")
        } catch ClientError.http(503) {}
    }

    @Test(.timeLimit(.minutes(1))) func deliversBeforeEOFAndStopsOnCancellation() async throws {
        let client = try CatalogReply.openStream.connect()
        let received = Mutex(0)
        let task = Task {
            try await client.watchSessionCatalog { event in
                #expect(event == .changed)
                received.withLock { $0 += 1 }
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            try await task.value
            Issue.record("Expected cancellation")
        } catch where isCancellation(error) {}
        #expect(received.withLock { $0 } == 1)
    }
}
