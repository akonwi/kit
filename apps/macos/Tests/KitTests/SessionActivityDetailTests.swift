import Foundation
import Testing
@testable import Kit

private final class ActivityDetailResponse: URLProtocol, @unchecked Sendable {
    static let waitingID = "session_" + String(repeating: "a", count: 32)
    static let runningID = "session_" + String(repeating: "b", count: 32)
    static let since = "2026-03-23T12:10:00.123456789Z"
    static let waiting = #"{"sessionId":"\#(waitingID)","status":"awaitingResponse","since":"\#(since)"}"#
    static let running = #"{"sessionId":"\#(runningID)","status":"running"}"#

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        #expect(url.path == "/v1/sessions/activity")
        #expect(url.query == (url.port == 19927 ? nil : "detail=attention"))
        #expect(request.httpMethod == "GET")
        let body = switch url.port {
        case 19921: #"{"detail":"attention","sessions":[\#(Self.waiting),\#(Self.running)]}"#
        case 19922: #"{"detail":"attention","sessions":[]}"#
        case 19923: #"{"sessions":[]}"#
        case 19924: #"{"detail":"attention","sessions":[{"sessionId":"\#(Self.waitingID)","status":"awaitingResponse"}]}"#
        case 19925: #"{"detail":"attention","sessions":[{"sessionId":"\#(Self.runningID)","status":"running","since":"\#(Self.since)"}]}"#
        case 19926: #"{"detail":"attention","sessions":[\#(Self.running),\#(Self.waiting)]}"#
        case 19927: #"{"sessions":[\#(Self.running)]}"#
        default: ""
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
            httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

struct SessionActivityDetailTests {
    private func client(_ port: Int) throws -> HTTPClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ActivityDetailResponse.self]
        return try HTTPClient(endpoint: URL(string: "http://127.0.0.1:\(port)")!, token: "test",
            instance: "test", serverID: "test", configuration: configuration)
    }

    @Test func detailSuppliesTheOldestPendingTimestamp() async throws {
        let entries = try await client(19921).sessionActivityByAttention()
        let waiting = try #require(entries[ActivityDetailResponse.waitingID])
        #expect(waiting.status == .awaitingResponse)
        let since = try #require(waiting.waitingSince)
        #expect(abs(since.timeIntervalSince1970 - 1_774_267_800.123) < 0.001)
        #expect(entries[ActivityDetailResponse.runningID] == .init(status: .running, waitingSince: nil))
    }

    @Test func anEmptyReportStillConfirmsThatTheModeIsSupported() async throws {
        #expect(try await client(19922).sessionActivityByAttention().isEmpty)
        await #expect(throws: SessionActivityDetailNotServed.self) {
            _ = try await client(19923).sessionActivityByAttention()
        }
    }

    @Test(arguments: [19924, 19925, 19926])
    func invalidAttentionDetailsAreRejected(port: Int) async throws {
        let error = await #expect(throws: ClientError.self) { _ = try await client(port).sessionActivityByAttention() }
        guard case .invalidPayload = error else { Issue.record("Expected invalid payload; got \(String(describing: error))"); return }
    }

    @Test func theExistingStatusReadDoesNotRequestDetail() async throws {
        #expect(try await client(19927).sessionActivity() == [ActivityDetailResponse.runningID: .running])
    }
}
