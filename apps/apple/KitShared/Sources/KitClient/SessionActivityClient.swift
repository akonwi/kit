import Foundation

/// A server that reports which of its sessions are working or awaiting a
/// response, as of the request.
public protocol SessionActivityClient: SessionClient {
    /// The status of each session that isn't idle, by session ID. A session
    /// it omits is idle.
    func sessionActivity() async throws -> [String: SessionTabStatus]
}

extension ServerClient: SessionActivityClient {
    public func sessionActivity() async throws -> [String: SessionTabStatus] {
        try await resolve().sessionActivity()
    }
}

/// Attention metadata from a lightweight report; idle sessions are omitted.
public struct SessionAttentionActivity: Equatable, Sendable {
    public let status: SessionTabStatus
    public let waitingSince: Date?

    public init(status: SessionTabStatus, waitingSince: Date? = nil) {
        self.status = status
        self.waitingSince = waitingSince
    }
}

/// The server did not confirm attention detail; use the ordered list instead.
public struct SessionActivityDetailNotServed: Error, Equatable, Sendable {
    public init() {}
}

/// A server that can confirm lightweight attention detail independent of its catalog.
public protocol SessionAttentionActivityClient: SessionClient {
    func sessionActivityByAttention() async throws -> [String: SessionAttentionActivity]
}

extension HTTPClient: SessionAttentionActivityClient {}

extension ServerClient: SessionAttentionActivityClient {
    public func sessionActivityByAttention() async throws -> [String: SessionAttentionActivity] {
        try await resolve().sessionActivityByAttention()
    }
}
