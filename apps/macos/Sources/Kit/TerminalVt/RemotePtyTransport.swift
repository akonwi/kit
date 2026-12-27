import Foundation

/// Wire representation of server-authoritative terminal metadata.
struct RemoteTerminalMetadata: Codable, Equatable, Sendable {
    var id: String
    var sessionId: String
    var title: String?
    var directory: String?
    var columns: UInt16
    var lines: UInt16
    var hasForegroundProcess: Bool
    var running: Bool
    var exitStatus: Int?
    var createdAt: String?
}

/// JSON frame sent from the Go server to an attached terminal client.
struct RemoteTerminalServerMessage: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case snapshot
        case output
        case metadata
        case exit
        case resync
    }

    var type: Kind
    var data: Data?
    var metadata: RemoteTerminalMetadata?
}

/// JSON frame sent from an attached terminal client to the Go server.
struct RemoteTerminalClientMessage: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case input
        case resize
        case snapshot
    }

    var type: Kind
    var data: Data?
    var columns: UInt16?
    var lines: UInt16?
}

/// `TerminalTransport` backed by a Kit Server's WebSocket attach endpoint
/// (`/v1/sessions/{sessionID}/terminals/{terminalID}/attach`).
@MainActor final class RemotePtyTransport: TerminalTransport {
    let request: URLRequest
    private let session: URLSession

    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private(set) var isRunning = false
    private(set) var hasForegroundProcess = false
    private(set) var metadata: RemoteTerminalMetadata?

    var onOutput: (([UInt8]) -> Void)?
    var onSnapshot: (([UInt8], RemoteTerminalMetadata?) -> Void)?
    var onMetadata: ((RemoteTerminalMetadata) -> Void)?
    var onExit: ((Int32) -> Void)?

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(request: URLRequest, session: URLSession = .shared) {
        self.request = request
        self.session = session
    }

    convenience init(url: URL, headers: [String: String] = [:], session: URLSession = .shared) {
        var req = URLRequest(url: url)
        for (name, value) in headers {
            req.setValue(value, forHTTPHeaderField: name)
        }
        self.init(request: req, session: session)
    }

    /// Builds the WebSocket attach URL from a server HTTP/HTTPS base URL.
    static func attachURL(baseURL: URL, sessionID: String, terminalID: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "https", "wss":
            components.scheme = "wss"
        default:
            components.scheme = "ws"
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/v1/sessions/\(sessionID)/terminals/\(terminalID)/attach"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    func start(columns: UInt16, lines: UInt16, widthPx _: UInt16, heightPx _: UInt16) throws {
        guard !isRunning else { return }
        let wsTask = session.webSocketTask(with: request)
        self.task = wsTask
        self.isRunning = true
        wsTask.resume()

        // Sync initial client dimensions with the server terminal.
        if columns > 0 && lines > 0 {
            resize(columns: columns, lines: lines, widthPx: 0, heightPx: 0)
        }

        receiveTask = Task { @MainActor [weak self] in
            await self?.receiveLoop(wsTask)
        }
    }

    func write(_ bytes: [UInt8]) {
        guard isRunning, !bytes.isEmpty else { return }
        send(RemoteTerminalClientMessage(type: .input, data: Data(bytes)))
    }

    func resize(columns: UInt16, lines: UInt16, widthPx _: UInt16, heightPx _: UInt16) {
        guard isRunning, columns > 0, lines > 0 else { return }
        send(RemoteTerminalClientMessage(type: .resize, columns: columns, lines: lines))
    }

    func requestSnapshot() {
        guard isRunning else { return }
        send(RemoteTerminalClientMessage(type: .snapshot))
    }

    func close() {
        guard isRunning || task != nil else { return }
        isRunning = false
        hasForegroundProcess = false
        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    private func send(_ message: RemoteTerminalClientMessage) {
        guard let task, let encoded = try? encoder.encode(message),
              let text = String(data: encoded, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    private func receiveLoop(_ wsTask: URLSessionWebSocketTask) async {
        while !Task.isCancelled && isRunning {
            do {
                let message = try await wsTask.receive()
                guard case .string(let text) = message,
                      let data = text.data(using: .utf8),
                      let decoded = try? decoder.decode(RemoteTerminalServerMessage.self, from: data) else {
                    continue
                }
                handle(decoded)
            } catch {
                break
            }
        }
        if isRunning {
            isRunning = false
            hasForegroundProcess = false
            onExit?(0)
        }
    }

    func handle(_ message: RemoteTerminalServerMessage) {
        switch message.type {
        case .snapshot, .resync:
            if let meta = message.metadata {
                applyMetadata(meta)
            }
            let bytes = message.data.map { Array($0) } ?? []
            if let onSnapshot {
                onSnapshot(bytes, message.metadata)
            } else if !bytes.isEmpty {
                onOutput?(bytes)
            }
        case .output:
            if let data = message.data, !data.isEmpty {
                onOutput?(Array(data))
            }
        case .metadata:
            if let meta = message.metadata {
                applyMetadata(meta)
            }
        case .exit:
            if let meta = message.metadata {
                applyMetadata(meta)
            }
            isRunning = false
            hasForegroundProcess = false
            onExit?(Int32(message.metadata?.exitStatus ?? 0))
        }
    }

    private func applyMetadata(_ meta: RemoteTerminalMetadata) {
        metadata = meta
        hasForegroundProcess = meta.hasForegroundProcess
        isRunning = meta.running
        onMetadata?(meta)
    }
}
