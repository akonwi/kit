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
///
/// Supports two-phase connection (`init()` followed by `connect(...)`) so the
/// terminal view can mount and accept focus/type-ahead keystrokes on Frame 0
/// while `createTerminal` and the WebSocket handshake complete asynchronously.
@MainActor public final class RemotePtyTransport: TerminalTransport {
    private static let maxPendingWriteBytes = 64 * 1024

    let request: URLRequest?
    private let session: URLSession

    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var attached = false
    private var closed = false
    private var pendingWrites: [[UInt8]] = []
    private var pendingWriteBytes = 0
    public private(set) var desiredSize: (columns: UInt16, lines: UInt16)?
    private var serverSize: (columns: UInt16, lines: UInt16)?

    public private(set) var isRunning = false
    public private(set) var hasForegroundProcess = false
    private(set) var metadata: RemoteTerminalMetadata?

    public var onOutput: (([UInt8]) -> Void)?
    var onSnapshot: (([UInt8], RemoteTerminalMetadata?) -> Void)?
    var onMetadata: ((RemoteTerminalMetadata) -> Void)?
    public var onExit: ((Int32) -> Void)?
    /// Optional test seam intercepting outgoing client messages.
    var sendHook: ((RemoteTerminalClientMessage) -> Void)?

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init() {
        self.request = nil
        self.session = .shared
    }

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

    public func start(columns: UInt16, lines: UInt16, widthPx _: UInt16, heightPx _: UInt16) throws {
        guard !isRunning, !closed else { return }
        isRunning = true
        if columns > 0 && lines > 0 && desiredSize == nil {
            desiredSize = (columns, lines)
        }
        if let request {
            connect(task: session.webSocketTask(with: request), initialColumns: 0, initialLines: 0)
        }
    }

    /// Attaches an active `URLSessionWebSocketTask` created after `createTerminal`
    /// resolves, syncing dimensions only if the pane resized while connecting and
    /// flushing any type-ahead input in FIFO order.
    public func connect(task wsTask: URLSessionWebSocketTask?, initialColumns: UInt16, initialLines: UInt16) {
        guard !closed, !attached else {
            wsTask?.cancel(with: .normalClosure, reason: nil)
            return
        }
        attached = true
        isRunning = true
        task = wsTask
        if initialColumns > 0 && initialLines > 0 {
            serverSize = (initialColumns, initialLines)
        }
        wsTask?.resume()

        if let desired = desiredSize,
           serverSize == nil || serverSize?.columns != desired.columns || serverSize?.lines != desired.lines {
            serverSize = desired
            send(RemoteTerminalClientMessage(type: .resize, columns: desired.columns, lines: desired.lines))
        }

        if !pendingWrites.isEmpty {
            let queued = pendingWrites
            pendingWrites.removeAll(keepingCapacity: false)
            pendingWriteBytes = 0
            for chunk in queued {
                send(RemoteTerminalClientMessage(type: .input, data: Data(chunk)))
            }
        }

        if let wsTask {
            receiveTask = Task { @MainActor [weak self] in
                await self?.receiveLoop(wsTask)
            }
        }
    }

    public func write(_ bytes: [UInt8]) {
        guard isRunning, !closed, !bytes.isEmpty else { return }
        guard attached else {
            let remaining = Self.maxPendingWriteBytes - pendingWriteBytes
            guard remaining > 0 else { return }
            let slice = bytes.count <= remaining ? bytes : Array(bytes.prefix(remaining))
            pendingWrites.append(slice)
            pendingWriteBytes += slice.count
            return
        }
        send(RemoteTerminalClientMessage(type: .input, data: Data(bytes)))
    }

    public func resize(columns: UInt16, lines: UInt16, widthPx _: UInt16, heightPx _: UInt16) {
        guard !closed, columns > 0, lines > 0 else { return }
        desiredSize = (columns, lines)
        guard isRunning, attached else { return }
        if let current = serverSize, current.columns == columns, current.lines == lines {
            return
        }
        serverSize = (columns, lines)
        send(RemoteTerminalClientMessage(type: .resize, columns: columns, lines: lines))
    }

    func requestSnapshot() {
        guard isRunning, attached, !closed else { return }
        send(RemoteTerminalClientMessage(type: .snapshot))
    }

    public func close() {
        guard !closed else { return }
        closed = true
        isRunning = false
        attached = false
        hasForegroundProcess = false
        pendingWrites.removeAll(keepingCapacity: false)
        pendingWriteBytes = 0
        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    private func send(_ message: RemoteTerminalClientMessage) {
        sendHook?(message)
        guard let task, let encoded = try? encoder.encode(message),
              let text = String(data: encoded, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    private func receiveLoop(_ wsTask: URLSessionWebSocketTask) async {
        while !Task.isCancelled && isRunning && !closed {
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
        if isRunning && !closed {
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
        if meta.columns > 0 && meta.lines > 0 {
            serverSize = (meta.columns, meta.lines)
        }
        hasForegroundProcess = meta.hasForegroundProcess
        isRunning = meta.running
        onMetadata?(meta)
    }
}
