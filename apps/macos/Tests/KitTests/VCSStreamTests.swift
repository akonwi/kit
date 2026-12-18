import Foundation
import HTTPTypes
import OpenAPIRuntime
import Synchronization
import Testing
@testable import Kit

private let vcsFrame = #"{"sessionId":"session_one","cwd":"/repo","status":{"root":"/repo","head":{"kind":"branch","name":"main"},"dirty":false,"pullRequest":{"number":42,"url":"https://github.com/a/b/pull/42"}}}"#

private func vcsRecord(_ data: String) -> String { "event: vcs.status\ndata: " + data + "\n\n" }

/// A `vcs.status` record padded with JSON whitespace to exactly `size` bytes
/// of field lines (excluding the dispatching blank line).
private func paddedRecord(size: Int) -> String {
    let fixed = "event: vcs.status\ndata: ".utf8.count + vcsFrame.utf8.count + 1
    return "event: vcs.status\ndata: " + vcsFrame + String(repeating: " ", count: size - fixed) + "\n\n"
}

private func errorBody(_ code: String) -> String { #"{"error":{"code":""# + code + #"","message":"rejected"}}"# }

private struct VCSScript {
    var status = 200
    var contentType = "text/event-stream; charset=utf-8"
    /// Chunks delivered after the given millisecond delay from the previous one.
    var chunks: [(Int, String)] = []
    var finish = true
}

private func vcsScript(_ port: Int) -> VCSScript {
    let fragmented = vcsRecord(vcsFrame)
    switch port {
    case 19601:
        return VCSScript(chunks: [(0, ": connected\n\n"), (0, String(fragmented.prefix(20))), (0, String(fragmented.dropFirst(20))),
                                  (0, ": heartbeat\r\n\r\n")])
    case 19602: return VCSScript(status: 401, contentType: "application/json", chunks: [(0, errorBody("unauthorized"))])
    case 19603: return VCSScript(chunks: [(0, ": connected\n\n"), (0, "event: vcs.status\ndata: " + vcsFrame + "\n")])
    case 19604: return VCSScript(status: 429, contentType: "application/json", chunks: [(0, errorBody("capacity_exceeded"))])
    case 19605: return VCSScript(status: 503, contentType: "application/json", chunks: [(0, errorBody("unavailable"))])
    case 19606: return VCSScript(status: 404, contentType: "application/json", chunks: [(0, errorBody("not_found"))])
    case 19607: return VCSScript(contentType: "application/x-ndjson", chunks: [(0, vcsFrame + "\n")])
    case 19608: return VCSScript(chunks: [(0, paddedRecord(size: 64 * 1024))])
    case 19609: return VCSScript(chunks: [(0, paddedRecord(size: 64 * 1024 + 1))])
    case 19610: return VCSScript(chunks: Array(repeating: (0, paddedRecord(size: 60 * 1024)), count: 12))
    case 19611, 19613: return VCSScript(chunks: [(0, ": connected\n\n")], finish: false)
    case 19612:
        // Delivered at once; the test paces it by when it reads each line.
        return VCSScript(chunks: [(0, ": connected\n\n")] + Array(repeating: (0, ": heartbeat\n\n"), count: 3) + [(0, vcsRecord(vcsFrame))],
                         finish: false)
    case 19614: return VCSScript(chunks: [(0, "event: vcs.status\ndata: {\"sessionId\":\"session_one\",\ndata: \"cwd\":\"/repo\"}\n\n")])
    case 19615: return VCSScript(chunks: [(0, "event: vcs.other\ndata: " + vcsFrame + "\n\n")])
    case 19617: return VCSScript(status: 404, contentType: "text/plain", chunks: [(0, "404 page not found\n")])
    case 19618: return VCSScript(status: 410, contentType: "application/json", chunks: [(0, errorBody("not_found"))])
    case 19619: return VCSScript(status: 429, contentType: "application/json", chunks: [(0, errorBody("unavailable"))])
    case 19616: return VCSScript(chunks: [(0, vcsRecord(vcsFrame.replacingOccurrences(of: "\"number\":42", with: "\"number\":42,\"nu\\u006dber\":43")))])
    case 19620: return VCSScript(contentType: "application/json", chunks: [(0, vcsFrame)])
    case 19621:
        return VCSScript(contentType: "application/json", chunks: [(0, vcsFrame.replacingOccurrences(of: "https://github.com/a/b/pull/42", with: "file:///tmp/a"))])
    case 19622: return VCSScript(status: 503, contentType: "application/json", chunks: [(0, errorBody("unavailable"))])
    case 19623: return VCSScript(contentType: "application/json", chunks: [(0, vcsFrame.replacingOccurrences(of: "\"dirty\":false", with: "\"dirty\":false,\"extra\":true"))])
    default: return VCSScript(status: 500, contentType: "application/json", chunks: [(0, errorBody("internal"))])
    }
}

private final class VCSResponse: URLProtocol, @unchecked Sendable {
    static let started = PortCounts()
    static let stopped = PortCounts()
    private let lock = NSLock()
    private var halted = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let port = url.port!
        Self.started.record(port)
        #expect(url.path == (port >= 19620 ? "/v1/sessions/session_one/vcs" : "/v1/sessions/session_one/vcs/events"))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test")
        #expect(request.value(forHTTPHeaderField: "X-Kit-Instance-ID") == "server")
        #expect(request.value(forHTTPHeaderField: "X-Kit-Protocol-Version") == String(kitWireVersion))
        if port == 19600 {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let script = vcsScript(port)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: script.status, httpVersion: nil,
            headerFields: ["Content-Type": script.contentType])!, cacheStoragePolicy: .notAllowed)
        play(script.chunks[...], finish: script.finish)
    }
    /// Delivers chunks strictly in order, each after its delay, then finishes.
    private func play(_ chunks: ArraySlice<(Int, String)>, finish: Bool) {
        guard let (after, chunk) = chunks.first else {
            if finish { client?.urlProtocolDidFinishLoading(self) }
            return
        }
        deliver(after: after) { this in
            this.client?.urlProtocol(this, didLoad: Data(chunk.utf8))
            this.play(chunks.dropFirst(), finish: finish)
        }
    }
    override func stopLoading() {
        lock.withLock { halted = true }
        Self.stopped.record(request.url!.port!)
    }
    private func deliver(after milliseconds: Int, _ action: @escaping @Sendable (VCSResponse) -> Void) {
        let work = { [self] in if !lock.withLock({ halted }) { action(self) } }
        if milliseconds == 0 { work() } else { DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds), execute: work) }
    }
}

private final class PortCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int: Int] = [:]
    func record(_ port: Int) { lock.withLock { counts[port, default: 0] += 1 } }
    func value(_ port: Int) -> Int { lock.withLock { counts[port] ?? 0 } }
}

/// A clock a test moves by hand.
private final class StreamClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ by: Duration) { instant.withLock { $0 = $0.advanced(by: by) } }
}

/// Sleeps that end only on `elapse()`. Each sleep reports its start on
/// `begins`, so after ending one a test knows the work that followed it is
/// done once the next begins. Cancellation ends a sleep as `Task.sleep`'s does.
private final class SteppedSleeper: Sendable {
    private struct State {
        var sleeping: CheckedContinuation<Void, any Error>?
        var cancelled = false
    }

    let begins: AsyncStream<Void>
    private let began: AsyncStream<Void>.Continuation
    private let state = Mutex(State())

    init() {
        let (begins, began) = AsyncStream<Void>.makeStream()
        self.begins = begins
        self.began = began
    }

    @Sendable func sleep(for duration: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelled = state.withLock { state -> Bool in
                    guard !state.cancelled else { return true }
                    state.sleeping = continuation
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) } else { began.yield() }
            }
        } onCancel: {
            let sleeping = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                state.cancelled = true
                defer { state.sleeping = nil }
                return state.sleeping
            }
            sleeping?.resume(throwing: CancellationError())
        }
    }

    /// Ends the current sleep, as though its time passed.
    func elapse() {
        let sleeping = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            defer { state.sleeping = nil }
            return state.sleeping
        }
        sleeping?.resume()
    }

    /// Ends `begins`, so a wait for another sleep returns.
    func finish() { began.finish() }
}

private actor VCSCollector {
    var numbers: [Int] = []
    var count = 0
    func append(_ value: WireSessionVCSStatus) {
        count += 1
        if let number = value.status?.pullRequest?.number { numbers.append(number) }
    }
}

@Suite(.serialized)
struct VCSStreamTests {
    private func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VCSResponse.self]
        return config
    }
    private func client(_ port: Int) throws -> HTTPClient {
        try HTTPClient(endpoint: URL(string: "http://127.0.0.1:\(port)")!, token: "test", instance: "server", serverID: "test", configuration: configuration())
    }
    private func watch(_ port: Int, _ collector: VCSCollector) async -> (any Error)? {
        do { try await client(port).watchVCS("session_one") { await collector.append($0) } }
        catch { return error }
        Issue.record("watchVCS returned without an error")
        return nil
    }
    /// Reads the stream through the transport directly with custom bounds.
    private func transportRecords(_ port: Int, idle: Duration) async throws -> [ServerSentEvent] {
        let endpoint = URL(string: "http://127.0.0.1:\(port)")!
        let transport = OpenAPITransport(endpoint: endpoint, token: "test", instance: "server",
            session: URLSession(configuration: configuration()),
            streams: ["streamSessionVCS": .init(maxRecordBytes: 64 * 1024, idleTimeout: idle)])
        let request = HTTPRequest(method: .get, scheme: nil, authority: nil, path: "/v1/sessions/session_one/vcs/events",
                                  headerFields: [HTTPField.Name("X-Kit-Protocol-Version")!: String(kitWireVersion)])
        let (_, body) = try await transport.send(request, body: nil, baseURL: endpoint, operationID: "streamSessionVCS")
        var events: [ServerSentEvent] = []
        for try await event in try #require(body).asDecodedServerSentEvents() { events.append(event) }
        return events
    }

    @Test func decodesGeneratedPayloadsAndRejectsMalformedRecords() throws {
        let state = try #require(try VCSStatusRecords.decode(ServerSentEvent(event: "vcs.status", data: vcsFrame), session: "session_one"))
        #expect(state.status?.head.name == "main")
        #expect(state.status?.head.kind == .value0)
        #expect(state.status?.pullRequest?.number == 42)
        #expect(try VCSStatusRecords.decode(ServerSentEvent(), session: "session_one") == nil)
        let invalid = [
            vcsFrame.replacingOccurrences(of: "\"number\":42", with: "\"number\":42,\"nu\\u006dber\":43"),
            vcsFrame.replacingOccurrences(of: "\"name\":\"main\"", with: "\"name\":\"\""),
            vcsFrame.replacingOccurrences(of: ",\"dirty\":false", with: ""),
            vcsFrame.replacingOccurrences(of: "https://github.com/a/b/pull/42", with: "file:///tmp/a"),
            vcsFrame.replacingOccurrences(of: "session_one", with: "session_other"),
            vcsFrame.replacingOccurrences(of: "\"branch\"", with: "\"tag\""),
            "{", "[]", vcsFrame + vcsFrame,
        ]
        for data in invalid {
            #expect(throws: (any Error).self) { try VCSStatusRecords.decode(ServerSentEvent(event: "vcs.status", data: data), session: "session_one") }
        }
        // A member the record doesn't declare is ignored (ADR 0095).
        let extended = vcsFrame.replacingOccurrences(of: "\"dirty\":false", with: "\"dirty\":false,\"extra\":true")
        let decoded = try #require(try VCSStatusRecords.decode(ServerSentEvent(event: "vcs.status", data: extended), session: "session_one"))
        #expect(decoded.status?.head.name == "main")
        #expect(decoded.status?.dirty == false)
        #expect(decoded.status?.pullRequest?.number == 42)
        for event in [ServerSentEvent(event: "vcs.other", data: vcsFrame), ServerSentEvent(event: "vcs.status"),
                      ServerSentEvent(data: vcsFrame), ServerSentEvent(id: "1", event: "vcs.status", data: vcsFrame),
                      ServerSentEvent(event: "vcs.status", data: vcsFrame + "\n{}")] {
            #expect(throws: Kit.ClientError.self) { try VCSStatusRecords.decode(event, session: "session_one") }
        }
    }

    @Test func streamsFragmentedRecordsAndIgnoresHeartbeats() async throws {
        let collector = VCSCollector()
        let error = await watch(19601, collector)
        guard case Kit.ClientError.disconnected? = error as? Kit.ClientError else { Issue.record("unexpected \(String(describing: error))"); return }
        #expect(await collector.numbers == [42])
    }

    @Test func mapsPreStreamErrorsByStatus() async throws {
        for (port, status) in [(19602, 401), (19604, 429), (19605, 503), (19606, 404)] {
            let collector = VCSCollector()
            let error = await watch(port, collector)
            guard case Kit.ClientError.http(let code)? = error as? Kit.ClientError else { Issue.record("\(port): \(String(describing: error))"); continue }
            #expect(code == status)
            #expect(await collector.count == 0)
        }
    }

    @Test func rejectsProtocolViolationsAsTerminal() async throws {
        let expectations: [(Int, (Kit.ClientError) -> Bool)] = [
            (19603, { if case .invalidPayload = $0 { true } else { false } }),
            (19607, { if case .invalidPayload = $0 { true } else { false } }),
            (19609, { if case .oversized = $0 { true } else { false } }),
            (19614, { if case .invalidPayload = $0 { true } else { false } }),
            (19615, { if case .invalidPayload = $0 { true } else { false } }),
            (19616, { if case .invalidPayload = $0 { true } else { false } }),
            // Pre-stream responses outside the contract: plain text, an
            // undeclared status, and an undeclared code for a declared status.
            (19617, { if case .invalidPayload = $0 { true } else { false } }),
            (19618, { if case .invalidPayload = $0 { true } else { false } }),
            (19619, { if case .invalidPayload = $0 { true } else { false } }),
        ]
        for (port, matches) in expectations {
            let collector = VCSCollector()
            let error = await watch(port, collector)
            guard let failure = error as? Kit.ClientError, matches(failure) else { Issue.record("\(port): \(String(describing: error))"); continue }
            #expect(await collector.count == 0)
        }
    }

    @Test func connectionFailuresBeforeAResponseStayTransient() async throws {
        let error = await watch(19600, VCSCollector())
        #expect(error != nil)
        #expect(!(error is Kit.ClientError), "a connection failure must not be classified as a protocol violation: \(String(describing: error))")
    }

    @Test func boundsEachRecordButNotTheTotalStream() async throws {
        let exact = VCSCollector()
        guard case Kit.ClientError.disconnected? = await watch(19608, exact) as? Kit.ClientError else { Issue.record("record at bound rejected"); return }
        #expect(await exact.count == 1)
        // 12 records of 60 KiB exceed the 512 KiB buffered-response cap.
        let many = VCSCollector()
        guard case Kit.ClientError.disconnected? = await watch(19610, many) as? Kit.ClientError else { Issue.record("long stream rejected"); return }
        #expect(await many.count == 12)
    }

    @Test func idleBoundEndsASilentStream() async throws {
        let started = ContinuousClock.now
        do {
            _ = try await transportRecords(19611, idle: .seconds(1))
            Issue.record("silent stream did not time out")
        } catch Kit.ClientError.disconnected {
            #expect(ContinuousClock.now - started >= .seconds(1))
        }
    }

    /// Each heartbeat restarts the idle bound, so a stream that only beats
    /// stays open long past it. Time moves only when the test moves it: the
    /// watchdog checks after each step, and the test reads the next
    /// heartbeat only once the watchdog has gone back to sleep.
    @Test func heartbeatsResetTheIdleBound() async throws {
        let clock = StreamClock(), sleeper = SteppedSleeper()
        let session = URLSession(configuration: configuration())
        defer { session.invalidateAndCancel() }
        // Ends a wait for a step that never comes, rather than hanging.
        let limit = Task {
            guard (try? await Task.sleep(for: eventuallyLimit)) != nil else { return }
            sleeper.finish()
            session.invalidateAndCancel()
        }
        defer { limit.cancel() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:19612/v1/sessions/session_one/vcs/events")!)
        request.setValue("Bearer test", forHTTPHeaderField: "Authorization")
        request.setValue("server", forHTTPHeaderField: "X-Kit-Instance-ID")
        request.setValue(String(kitWireVersion), forHTTPHeaderField: "X-Kit-Protocol-Version")
        let (bytes, _) = try await session.bytes(for: request)
        let idle = Duration.seconds(4)
        let body = EventStreamBody(bytes: bytes, bounds: .init(maxRecordBytes: 64 * 1024, idleTimeout: idle),
                                   now: { clock.now }, sleep: sleeper.sleep)
        var sleeps = sleeper.begins.makeAsyncIterator()
        var lines = body.chunks().makeAsyncIterator()
        /// Reads lines through the next boundary.
        func record() async throws -> [String] {
            var record: [String] = []
            while let line = try await lines.next() {
                record.append(String(decoding: line, as: UTF8.self))
                if line.first == 10 || line.first == 13 { break }
            }
            return record
        }

        var slept = await sleeps.next() != nil
        #expect(slept)
        var got = try await record()
        #expect(got == [": connected\n", "\n"])
        for beat in 1...3 {
            // Three quarters of the bound pass since the last boundary; the
            // watchdog checks, finds the stream live, and sleeps again.
            clock.advance(idle * 3 / 4)
            sleeper.elapse()
            slept = await sleeps.next() != nil
            #expect(slept, "the watchdog ended the stream before heartbeat \(beat)")
            got = try await record()
            #expect(got == [": heartbeat\n", "\n"])
        }
        // More than twice the bound after the stream opened, its record arrives.
        got = try await record()
        #expect(got == ["event: vcs.status\n", "data: \(vcsFrame)\n", "\n"])
        // Then it falls silent past the bound, and the watchdog ends it.
        clock.advance(idle + .seconds(1))
        sleeper.elapse()
        do {
            _ = try await lines.next()
            Issue.record("a stream silent past its bound stayed open")
        } catch Kit.ClientError.disconnected {}
    }

    @Test func streamBodyAdmitsOnlyOneConsumer() async throws {
        let session = URLSession(configuration: configuration())
        var request = URLRequest(url: URL(string: "http://127.0.0.1:19608/v1/sessions/session_one/vcs/events")!)
        request.setValue("Bearer test", forHTTPHeaderField: "Authorization")
        request.setValue("server", forHTTPHeaderField: "X-Kit-Instance-ID")
        request.setValue(String(kitWireVersion), forHTTPHeaderField: "X-Kit-Protocol-Version")
        let (bytes, _) = try await session.bytes(for: request)
        let body = EventStreamBody(bytes: bytes, bounds: .init(maxRecordBytes: 64 * 1024, idleTimeout: .seconds(5)))
        let first = body.chunks()
        do {
            for try await _ in body.chunks() {}
            Issue.record("second consumer was admitted")
        } catch Kit.ClientError.invalidPayload {}
        var lines = 0
        for try await _ in first { lines += 1 }
        #expect(lines == 3)
        session.invalidateAndCancel()
    }

    @Test func cancellationClosesAnIdleStream() async throws {
        let client = try client(19613)
        let task = Task { try await client.watchVCS("session_one") { _ in Issue.record("unexpected record") } }
        // Cancel once the stream is open and idle.
        try await eventually { VCSResponse.started.value(19613) > 0 }
        task.cancel()
        try await eventually { VCSResponse.stopped.value(19613) != 0 }
        _ = await task.result
        #expect(VCSResponse.stopped.value(19613) == 1)
        withExtendedLifetime(client) {}
    }

    @Test func generatedClientReadsStatus() async throws {
        let read = try await client(19620).vcs("session_one")
        #expect(read.status?.pullRequest?.number == 42)
        #expect(read.status?.head.kind == .value0)
        let sanitized = try await client(19621).vcs("session_one")
        #expect(sanitized.status?.head.name == "main")
        #expect(sanitized.status?.pullRequest == nil)
        do { _ = try await client(19622).vcs("session_one"); Issue.record("expected unavailable") }
        catch Kit.ClientError.http(503) {}
        let extended = try await client(19623).vcs("session_one")
        #expect(extended.status?.head.name == "main")
        #expect(extended.status?.dirty == false)
    }
}
