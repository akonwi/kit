import Foundation

public protocol SessionDisposalClient: SessionClient {
    func disposeSession(_ id: String) async throws
}

extension ServerClient: SessionDisposalClient {
    public func disposeSession(_ id: String) async throws {
        try await resolve().disposeSession(id)
    }
}

public protocol SessionDeletionClient: SessionClient {
    func deleteSession(_ id: String) async throws
    /// Deletes a session, confirming that its running background tasks
    /// stop when `cancelTasks` is set (ADR 0091). Without it, a session with
    /// running tasks refuses with a conflict.
    func deleteSession(_ id: String, cancelTasks: Bool) async throws
}

extension SessionDeletionClient {
    public func deleteSession(_ id: String, cancelTasks: Bool) async throws {
        try await deleteSession(id)
    }
}

extension ServerClient: SessionDeletionClient {
    public func deleteSession(_ id: String) async throws {
        try await deleteSession(id, cancelTasks: false)
    }

    public func deleteSession(_ id: String, cancelTasks: Bool) async throws {
        let transport: HTTPClient
        do { transport = try await resolve() }
        catch { throw MutationNotSent(reason: error.localizedDescription) }
        try await transport.deleteSession(id, cancelTasks: cancelTasks)
    }
}

extension Notification.Name {
    public static let kitSessionDeleted = Notification.Name("kitSessionDeleted")
}

/// A lost acknowledgement is resolved by reading authoritative state, never retrying DELETE.
public enum SessionDeletion {
    /// What every client's delete confirmation says, without the session's
    /// name or its tasks' keys.
    public static let title = "Delete this session"
    public static func message(stopsTasks: Bool) -> String {
        stopsTasks ? "Running tasks will stop. This cannot be undone." : "This cannot be undone."
    }

    /// Whether a session runs background tasks, which deleting it stops.
    /// A client that can't tell says nothing of them; the server refuses a
    /// deletion that would stop tasks it didn't confirm.
    public static func stopsTasks(_ id: String, client: any SessionClient) async -> Bool {
        guard let tasks = client as? any BackgroundTaskClient else { return false }
        return (try? await tasks.backgroundTasks(session: id, running: true, limit: 1).isEmpty == false) ?? false
    }

    /// Whether a deletion failed because the session runs tasks the
    /// deletion didn't confirm stopping.
    public static func refusedForTasks(_ error: Error) -> Bool {
        if case ClientError.http(409) = error { return true }
        return false
    }

    public static func perform(_ id: String, client: any SessionDeletionClient, cancelTasks: Bool = false) async throws {
        do { try await client.deleteSession(id, cancelTasks: cancelTasks) }
        catch {
            let failure = error
            if case ClientError.http(404) = failure { return }
            do { _ = try await client.snapshot(id) }
            catch ClientError.http(404) { return }
            catch ClientError.missingSession { return }
            catch { throw failure }
            throw failure
        }
    }
}
