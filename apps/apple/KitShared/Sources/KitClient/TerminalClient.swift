import Foundation

/// A server-authoritative interactive terminal attached to a Kit session.
public struct RemoteTerminalRecord: Codable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let title: String?
    public let directory: String?
    public let columns: UInt16
    public let lines: UInt16
    public let hasForegroundProcess: Bool
    public let running: Bool
    public let exitStatus: Int?
    public let createdAt: String?

    public init(
        id: String,
        sessionId: String,
        title: String? = nil,
        directory: String? = nil,
        columns: UInt16,
        lines: UInt16,
        hasForegroundProcess: Bool,
        running: Bool,
        exitStatus: Int? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.title = title
        self.directory = directory
        self.columns = columns
        self.lines = lines
        self.hasForegroundProcess = hasForegroundProcess
        self.running = running
        self.exitStatus = exitStatus
        self.createdAt = createdAt
    }

    public init(_ wire: Components.Schemas.TerminalInfo) {
        self.init(
            id: wire.id,
            sessionId: wire.sessionId,
            title: wire.title,
            directory: wire.directory,
            columns: UInt16(clamping: wire.columns),
            lines: UInt16(clamping: wire.lines),
            hasForegroundProcess: wire.hasForegroundProcess,
            running: wire.running,
            exitStatus: wire.exitStatus,
            createdAt: wire.createdAt
        )
    }
}

/// Client operations for server-authoritative interactive terminals (ADR 0101).
public protocol TerminalClient: SessionClient {
    func listTerminals(session id: String) async throws -> [RemoteTerminalRecord]
    func createTerminal(
        session id: String,
        directory: String?,
        command: [String]?,
        columns: UInt16?,
        lines: UInt16?
    ) async throws -> RemoteTerminalRecord
    func warmTerminal(session id: String, directory: String?) async throws
    func deleteTerminal(session id: String, terminalID: String) async throws
    func terminalAttachRequest(session id: String, terminalID: String) async throws -> URLRequest
    func terminalWebSocketTask(session id: String, terminalID: String) async throws -> URLSessionWebSocketTask
}

public extension TerminalClient {
    func warmTerminal(session _: String, directory _: String?) async throws {}

    func terminalWebSocketTask(session id: String, terminalID: String) async throws -> URLSessionWebSocketTask {
        let request = try await terminalAttachRequest(session: id, terminalID: terminalID)
        return URLSession.shared.webSocketTask(with: request)
    }
}
