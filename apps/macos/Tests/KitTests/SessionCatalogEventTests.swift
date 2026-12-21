import Foundation
import KitClient
import Synchronization
import Testing

private let catalogEvent = "event: session.catalog.changed\ndata: {\"changed\":true}\n\n"

private enum CatalogReply: Int {
    case events = 19321, openStream, comments, falseChange, missingChange, duplicateChange, unknownEvent, cursor, multiline,
         truncated, oversized, wrongContentType, olderServer, unavailable

    var response: (status: Int, contentType: String, body: String) {
        switch self {
        case .events, .openStream:
            (200, "text/event-stream", catalogEvent + ": heartbeat\r\n\r\n" +
             "event: session.catalog.changed\ndata: {\"changed\":true,\"future\":1}\n\n")
        case .comments: (200, "text/event-stream", ": heartbeat\n\n")
        case .falseChange: (200, "text/event-stream", "event: session.catalog.changed\ndata: {\"changed\":false}\n\n")
        case .missingChange: (200, "text/event-stream", "event: session.catalog.changed\ndata: {}\n\n")
        case .duplicateChange: (200, "text/event-stream", "event: session.catalog.changed\ndata: {\"changed\":true,\"changed\":true}\n\n")
        case .unknownEvent: (200, "text/event-stream", "event: session.deleted\ndata: {\"changed\":true}\n\n")
        case .cursor: (200, "text/event-stream", "id: 1\n" + catalogEvent)
        case .multiline: (200, "text/event-stream", "event: session.catalog.changed\ndata: {\ndata: \"changed\":true}\n\n")
        case .truncated: (200, "text/event-stream", String(catalogEvent.dropLast()))
        case .oversized: (200, "text/event-stream", ":" + String(repeating: " ", count: 1024) + "\n\n")
        case .wrongContentType: (200, "application/json", #"{"changed":true}"#)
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
    @Test func eachConnectionDeliversInitialAndLiveInvalidations() async throws {
        let client = try CatalogReply.events.connect()
        for _ in 0..<2 {
            let received = Mutex(0)
            do {
                try await client.watchSessionCatalog { received.withLock { $0 += 1 } }
                Issue.record("Expected the stream to end with a disconnect")
            } catch ClientError.disconnected {}
            #expect(received.withLock { $0 } == 2)
        }
    }

    @Test func aHeartbeatAloneDoesNotInvalidate() async throws {
        do {
            try await CatalogReply.comments.connect().watchSessionCatalog { Issue.record("Expected no invalidation") }
            Issue.record("Expected the stream to end with a disconnect")
        } catch ClientError.disconnected {}
    }

    @Test(arguments: [CatalogReply.falseChange, .missingChange, .duplicateChange, .unknownEvent, .cursor, .multiline,
                      .truncated, .wrongContentType])
    fileprivate func rejectsBadResponses(_ reply: CatalogReply) async throws {
        do {
            try await reply.connect().watchSessionCatalog { Issue.record("Expected no invalidation") }
            Issue.record("Expected invalidPayload")
        } catch ClientError.invalidPayload {}
    }

    @Test func enforcesTheStreamRecordBound() async throws {
        do {
            try await CatalogReply.oversized.connect().watchSessionCatalog { Issue.record("Expected no invalidation") }
            Issue.record("Expected oversized")
        } catch ClientError.oversized {}
    }

    @Test func distinguishesAnOlderServerFromAServiceFailure() async throws {
        await #expect(throws: SessionCatalogNotServed.self) {
            try await CatalogReply.olderServer.connect().watchSessionCatalog { Issue.record("Expected no invalidation") }
        }
        do {
            try await CatalogReply.unavailable.connect().watchSessionCatalog { Issue.record("Expected no invalidation") }
            Issue.record("Expected HTTP 503")
        } catch ClientError.http(503) {}
    }

    @Test(.timeLimit(.minutes(1))) func deliversBeforeEOFAndStopsOnCancellation() async throws {
        let client = try CatalogReply.openStream.connect()
        let received = Mutex(0)
        let task = Task {
            try await client.watchSessionCatalog {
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
