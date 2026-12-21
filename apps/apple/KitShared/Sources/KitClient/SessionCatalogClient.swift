/// An older server does not serve catalog invalidations.
public struct SessionCatalogNotServed: Error, Equatable {
    public init() {}
}

/// A server that reports when its session catalog needs refreshing.
public protocol SessionCatalogWatchingClient: SessionClient {
    /// Runs one connection. The server sends an invalidation on every connect,
    /// then sends further invalidations, which may be coalesced. Each tells the
    /// caller to refresh `sessions()`, not to apply a delta. There is no cursor
    /// or replay. A clean close throws `ClientError.disconnected`; an older
    /// server throws `SessionCatalogNotServed`.
    func watchSessionCatalog(receive: @escaping @Sendable () async -> Void) async throws
}

extension ServerClient: SessionCatalogWatchingClient {
    public func watchSessionCatalog(receive: @escaping @Sendable () async -> Void) async throws {
        try await resolve().watchSessionCatalog(receive: receive)
    }
}
