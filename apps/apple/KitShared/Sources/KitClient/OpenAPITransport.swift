import Foundation
import HTTPTypes
import HTTPTypesFoundation
import OpenAPIRuntime
import Synchronization

/// Kit-owned transport for generated OpenAPI clients.
///
/// Generated code owns operation serialization while this transport retains the
/// daemon's loopback, bearer-token, no-redirect, and bounded-request policies.
/// Ordinary responses are fully buffered; the server bounds them, and
/// transcript responses are bounded by pagination (ADR 0039). Successful stream
/// operations (ADR 0035) instead return a pull-based body that bounds each
/// record and the idle time between records, because a stream has no end.
public final class OpenAPITransport: ClientTransport, @unchecked Sendable {
    /// Per-operation bounds for server-push streams.
    public struct StreamBounds: Sendable {
        /// Maximum bytes of one record's field lines, including terminators.
        public let maxRecordBytes: Int
        /// Longest silence allowed between record or heartbeat boundaries.
        public let idleTimeout: Duration

    public init(maxRecordBytes: Int, idleTimeout: Duration) {
        self.maxRecordBytes = maxRecordBytes
        self.idleTimeout = idleTimeout
    }
    }

    /// The contract's stream operations. Record bounds mirror each operation's
    /// `x-kit-stream.maxRecordBytes`; the idle bound allows three missed
    /// 15-second heartbeats.
    public static let streamOperations: [String: StreamBounds] = [
        "streamSessionVCS": StreamBounds(maxRecordBytes: 64 * 1024, idleTimeout: .seconds(45)),
        "streamSessionPullRequest": StreamBounds(maxRecordBytes: 64 * 1024, idleTimeout: .seconds(45)),
        "streamPluginToasts": StreamBounds(maxRecordBytes: 32 * 1024, idleTimeout: .seconds(45)),
        "streamViewReveals": StreamBounds(maxRecordBytes: 1024, idleTimeout: .seconds(45)),
        "streamServerEvents": StreamBounds(maxRecordBytes: 1024, idleTimeout: .seconds(45)),
        Operations.StreamSessionCatalogEvents.id: StreamBounds(maxRecordBytes: 256 * 1024, idleTimeout: .seconds(45)),
        "streamSessionEvents": StreamBounds(maxRecordBytes: 540_672, idleTimeout: .seconds(45)),
    ]

    private let endpoint: URL
    private let token: String
    private let instance: String
    private let session: URLSession
    private let streams: [String: StreamBounds]
    private let maximumRequestBytes = 1 * 1024 * 1024
    private let failures: TransportFailures?

    public init(endpoint: URL, token: String, instance: String, session: URLSession,
         streams: [String: StreamBounds] = OpenAPITransport.streamOperations, failures: TransportFailures? = nil) {
        self.endpoint = endpoint
        self.token = token
        self.instance = instance
        self.session = session
        self.streams = streams
        self.failures = failures
    }

    public func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        guard baseURL == endpoint, let path = request.path,
              let url = URL(string: path, relativeTo: endpoint)?.absoluteURL,
              url.scheme == endpoint.scheme, url.host == endpoint.host, url.port == endpoint.port else {
            throw ClientError.invalidEndpoint
        }
        let complete = HTTPRequest(method: request.method, url: url, headerFields: request.headerFields)
        guard var urlRequest = URLRequest(httpRequest: complete) else { throw ClientError.invalidEndpoint }
        let legacyJSONContentType = [Operations.StartPromptCommand.id, Operations.RespondInteraction.id,
                                     Operations.SubmitPrompt.id].contains(operationID)
        if legacyJSONContentType,
           urlRequest.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8" {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // Redeeming a pairing code is the one operation sent without a
        // credential or instance.
        if !token.isEmpty { urlRequest.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if !instance.isEmpty { urlRequest.setValue(instance, forHTTPHeaderField: "X-Kit-Instance-ID") }
        urlRequest.setValue(String(kitWireVersion), forHTTPHeaderField: "X-Kit-Protocol-Version")
        if let body {
            urlRequest.httpBody = try await Data(collecting: body, upTo: maximumRequestBytes)
        }

        let (bytes, response) = try await TransportFailures.bytes(session, urlRequest, reporting: failures)
        guard let response = response as? HTTPURLResponse, let httpResponse = response.httpResponse else {
            bytes.task.cancel()
            throw ClientError.invalidPayload
        }
        if let bounds = streams[operationID], response.statusCode == 200 {
            guard response.mimeType == "text/event-stream" else {
                bytes.task.cancel()
                throw ClientError.invalidPayload
            }
            // Ownership of the request passes to the body, which cancels it
            // when released, canceled, or idle beyond its bound.
            let stream = EventStreamBody(bytes: bytes, bounds: bounds)
            return (httpResponse, HTTPBody(stream.chunks(), length: .unknown, iterationBehavior: .single))
        }
        defer { bytes.task.cancel() }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in bytes { data.append(byte) }
        return (httpResponse, data.isEmpty ? nil : HTTPBody(data))
    }
}

/// Reports requests that suggest a transport's verified server has changed:
/// one that couldn't reach it, or a response refusing its credential or
/// instance. Its owner then verifies the server again.
public final class TransportFailures: Sendable {
    public init() {}

    public enum Failure: Equatable, Sendable {
        /// The server couldn't be reached.
        case unreachable
        /// The server refused the credential (401).
        case refused
        /// The server answered as another instance or for another host (409, 421).
        case changed
    }

    private let action = Mutex<(@Sendable (Failure) -> Void)?>(nil)

    public func connect(_ action: @escaping @Sendable (Failure) -> Void) {
        self.action.withLock { $0 = action }
    }

    public func report(_ failure: Failure) {
        action.withLock { $0 }?(failure)
    }

    public static func upload(_ session: URLSession, _ request: URLRequest, file: URL,
                              reporting failures: TransportFailures?) async throws -> (Data, URLResponse) {
        let result: (Data, URLResponse)
        do { result = try await session.upload(for: request, fromFile: file) }
        catch {
            if !isCancellation(error) { failures?.report(.unreachable) }
            throw error
        }
        switch (result.1 as? HTTPURLResponse)?.statusCode {
        case 401: failures?.report(.refused)
        case 409, 421: failures?.report(.changed)
        default: break
        }
        return result
    }

    /// Sends a request, reporting a failure to `failures`. Cancellation is
    /// not a failure.
    public static func bytes(_ session: URLSession, _ request: URLRequest,
                      reporting failures: TransportFailures?) async throws -> (URLSession.AsyncBytes, URLResponse) {
        let result: (URLSession.AsyncBytes, URLResponse)
        do { result = try await session.bytes(for: request) }
        catch {
            if !isCancellation(error) { failures?.report(.unreachable) }
            throw error
        }
        switch (result.1 as? HTTPURLResponse)?.statusCode {
        case 401: failures?.report(.refused)
        case 409, 421: failures?.report(.changed)
        default: break
        }
        return result
    }
}

/// A pull-based SSE body that yields one line per chunk. It fails with
/// `ClientError.oversized` when a record's lines exceed the record bound,
/// `ClientError.invalidPayload` for a line that is not UTF-8 or a record
/// truncated by the end of the response, and
/// `ClientError.disconnected` when no record or heartbeat boundary arrives
/// within the idle bound. There is no total length cap.
public final class EventStreamBody: @unchecked Sendable {
    private var iterator: URLSession.AsyncBytes.AsyncIterator
    private let task: URLSessionDataTask
    private let bounds: OpenAPITransport.StreamBounds
    private let lock = NSLock()
    private let now: @Sendable () -> ContinuousClock.Instant
    private var lastBoundary: ContinuousClock.Instant
    private var timedOut = false
    private var finished = false
    private var claimed = false
    private var recordBytes = 0
    private var watchdog: Task<Void, Never>?

    /// `now` and `sleep` measure the idle bound; tests pass their own to
    /// move time by hand.
    public init(bytes: URLSession.AsyncBytes, bounds: OpenAPITransport.StreamBounds,
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        iterator = bytes.makeAsyncIterator()
        task = bytes.task
        self.bounds = bounds
        self.now = now
        lastBoundary = now()
        let interval = bounds.idleTimeout / 4
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await sleep(interval)
                guard let self, self.expireIfIdle() else { continue }
                return
            }
        }
    }

    deinit {
        watchdog?.cancel()
        task.cancel()
    }

    /// The body's chunks. Only the first call yields the response; later
    /// calls fail, so one iterator owns the byte iterator and framing state.
    /// The unfolding closure runs sequentially for that single iterator, and
    /// the lock guards only the state shared with the watchdog.
    public func chunks() -> AsyncThrowingStream<ArraySlice<UInt8>, any Error> {
        let first = lock.withLock { () -> Bool in
            defer { claimed = true }
            return !claimed
        }
        guard first else { return AsyncThrowingStream { $0.finish(throwing: ClientError.invalidPayload) } }
        return AsyncThrowingStream(unfolding: { [self] in
            try await withTaskCancellationHandler {
                try await self.nextLine()
            } onCancel: {
                // AsyncBytes may wait on an idle stream without observing
                // cancellation. Close the request immediately.
                self.task.cancel()
            }
        })
    }

    private func expireIfIdle() -> Bool {
        let expired = lock.withLock {
            guard !finished, now() - lastBoundary > bounds.idleTimeout else { return false }
            timedOut = true
            return true
        }
        if expired { task.cancel() }
        return expired
    }

    private func nextLine() async throws -> ArraySlice<UInt8>? {
        var line: [UInt8] = []
        do {
            while let byte = try await iterator.next() {
                try Task.checkCancellation()
                line.append(byte)
                if byte == 10, line == [10] || line == [13, 10] {
                    // A blank line dispatches a record or ends a heartbeat.
                    recordBytes = 0
                    lock.withLock { lastBoundary = now() }
                    return ArraySlice(line)
                }
                guard recordBytes + line.count <= bounds.maxRecordBytes else { throw ClientError.oversized }
                guard byte == 10 else { continue }
                // Event streams are UTF-8; never let decoding replace bytes.
                guard String(bytes: line, encoding: .utf8) != nil else { throw ClientError.invalidPayload }
                recordBytes += line.count
                return ArraySlice(line)
            }
        } catch {
            if lock.withLock({ timedOut }) { throw ClientError.disconnected }
            throw error
        }
        lock.withLock { finished = true }
        // A record without its dispatching blank line is truncated framing,
        // not an update; SSE decoders would silently drop it.
        guard line.isEmpty, recordBytes == 0 else { throw ClientError.invalidPayload }
        return nil
    }
}
