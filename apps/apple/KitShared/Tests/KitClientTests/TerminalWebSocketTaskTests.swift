import CryptoKit
import Foundation
import Network
import Synchronization
import Testing
@testable import KitClient

struct TerminalWebSocketTaskTests {
    /// Regression test: `ServerClient.resolve()` creates an ephemeral `HTTPClient`
    /// for local homes (and rotates cached clients for remote servers). When that
    /// `HTTPClient` deallocates, its `URLSession` is invalidated, which must NOT
    /// cancel a `URLSessionWebSocketTask` previously returned by `terminalWebSocketTask`.
    @Test func webSocketTaskSurvivesHTTPClientDeallocation() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let port = try await server.start()

        let task: URLSessionWebSocketTask
        do {
            let client = try HTTPClient(
                endpoint: URL(string: "http://127.0.0.1:\(port)")!,
                token: "test-token",
                instance: "inst-1",
                serverID: "local"
            )
            task = try await client.terminalWebSocketTask(session: "sess-1", terminalID: "term-1")
            // `client` deallocates here, running `HTTPClient.deinit`.
        }

        task.resume()
        let message = try await task.receive()
        switch message {
        case .string(let text):
            #expect(text == #"{"type":"snapshot"}"#)
        case .data(let data):
            #expect(String(data: data, encoding: .utf8) == #"{"type":"snapshot"}"#)
        @unknown default:
            Issue.record("Unexpected WebSocket message case")
        }
        task.cancel(with: .normalClosure, reason: nil)
    }
}

private final class LoopbackWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kit.test.ws")

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        let resumed = Mutex(false)
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    continuation.resume(returning: self?.listener.port?.rawValue ?? 0)
                case .failed(let error):
                    guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
            guard let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            guard let keyLine = request.components(separatedBy: "\r\n").first(where: {
                $0.lowercased().hasPrefix("sec-websocket-key:")
            }) else {
                connection.cancel()
                return
            }
            let key = keyLine.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
            let acceptInput = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            let acceptHash = Data(Insecure.SHA1.hash(data: Data(acceptInput.utf8))).base64EncodedString()
            let response = "HTTP/1.1 101 Switching Protocols\r\n"
                + "Upgrade: websocket\r\n"
                + "Connection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(acceptHash)\r\n\r\n"
            let payload = Data(#"{"type":"snapshot"}"#.utf8)
            var frame = Data([0x81, UInt8(payload.count)])
            frame.append(payload)
            var bytes = Data(response.utf8)
            bytes.append(frame)
            connection.send(content: bytes, completion: .idempotent)
        }
    }
}
