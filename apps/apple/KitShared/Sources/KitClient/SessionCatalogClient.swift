import Foundation
import OpenAPIRuntime

/// An older server does not serve catalog updates.
public struct SessionCatalogNotServed: Error, Equatable {
    public init() {}
}

/// A change to the server's persisted session catalog.
public enum SessionCatalogEvent: Equatable, Sendable {
    /// Refresh `sessions()` to replace the catalog.
    case changed
    /// Upsert a newly listed session summary by ID.
    case created(SessionExcerpt)
    /// Upsert a replacement session summary by ID.
    case updated(SessionExcerpt)
    /// Remove the session with this ID.
    case deleted(String)

    static func decode(_ event: ServerSentEvent) throws -> Self? {
        if event.event == nil, event.data == nil, event.id == nil, event.retry == nil { return nil }
        guard event.id == nil, event.retry == nil, let data = event.data, !data.contains("\n") else {
            throw ClientError.invalidPayload
        }
        let bytes = Data(data.utf8)
        guard StrictJSON.uniqueMembers(bytes),
              let record = try? JSONDecoder().decode(Components.Schemas.SessionCatalogEvent.self, from: bytes) else {
            throw ClientError.invalidPayload
        }
        switch record {
        case .session_catalog_changed where event.event == "session.catalog.changed":
            return .changed
        case .session_created(let payload) where event.event == "session.created":
            return .created(try persistedSummary(payload.session))
        case .session_updated(let payload) where event.event == "session.updated":
            return .updated(try persistedSummary(payload.session))
        case .session_deleted(let payload) where event.event == "session.deleted" && SessionDeletionRecords.validSessionID(payload.sessionId):
            return .deleted(payload.sessionId)
        default:
            throw ClientError.invalidPayload
        }
    }

    private static func persistedSummary(_ session: WireSessionInfo) throws -> SessionExcerpt {
        guard session.temporary != true, SessionDeletionRecords.validSessionID(session.id) else {
            throw ClientError.invalidPayload
        }
        return try SessionProjection.summary(session)
    }
}

/// A server that reports changes to its session catalog.
public protocol SessionCatalogWatchingClient: SessionClient {
    /// Runs one connection. Each connection begins with `.changed`, followed
    /// by live deltas. A later `.changed` tells the caller to refresh rather
    /// than apply a delta. There is no cursor or replay. A clean close throws
    /// `ClientError.disconnected`; an older server throws `SessionCatalogNotServed`.
    func watchSessionCatalog(receive: @escaping @Sendable (SessionCatalogEvent) async -> Void) async throws
}

extension ServerClient: SessionCatalogWatchingClient {
    public func watchSessionCatalog(receive: @escaping @Sendable (SessionCatalogEvent) async -> Void) async throws {
        try await resolve().watchSessionCatalog(receive: receive)
    }
}
