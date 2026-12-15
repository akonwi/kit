import Foundation
import Observation

/// The sessions one server lists. Every window shares a server's catalog.
@MainActor @Observable
final class SessionCatalog {
    let client: any SessionClient
    private(set) var sessions: [SessionExcerpt] = []
    /// Whether the catalog has loaded at least once.
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var error: String?
    private var generation = UUID()
    /// Sessions recently deleted, so a list read meanwhile leaves them out.
    private var deleted = DeletionFence()
    private(set) var sidebarActivity: [String: SessionTabStatus] = [:]
    @ObservationIgnored private var sidebarRefresh: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var sidebarRefreshedAt: ContinuousClock.Instant?
    static let sidebarRefreshInterval: Duration = .seconds(15)

    init(client: any SessionClient) {
        self.client = client
    }

    var serverID: String { client.serverID }

    func sessionDeleted(_ identity: SessionIdentity) {
        guard identity.server == client.serverID else { return }
        deleted.record(identity.session)
        sessions.removeAll { $0.id == identity.session }
    }

    /// Whether the session was deleted, as far as the catalog remembers,
    /// since it was last reset.
    func wasDeleted(_ id: String) -> Bool { deleted.contains(id) }

    /// The persistent sessions the catalog lists, which a reconnecting
    /// server is asked about (ADR 0089).
    var persistentSessionIDs: [String] { sessions.filter { $0.isTemporary != true }.map(\.id) }

    func recordCreated(_ session: SessionExcerpt) {
        sessions.removeAll { $0.id == session.id }
        sessions.insert(session, at: 0)
    }

    /// Forgets the catalog, as when its server's name is pointed at another
    /// home, superseding a load in progress.
    func reset() {
        generation = UUID()
        sessions = []
        loaded = false
        loading = false
        error = nil
        deleted = DeletionFence()
        sidebarActivity = [:]
        sidebarRefresh?.task.cancel()
        sidebarRefresh = nil
        sidebarRefreshedAt = nil
    }

    /// Loads the catalog. Overlapping requests coalesce.
    func refresh() async {
        guard !loading else { return }
        await load()
    }

    /// Visible sidebars share the last sample and at most one request per
    /// server. A retry can bypass the interval, not a request in flight: it
    /// waits for that one, as every other caller does.
    func refreshSidebar(force: Bool = false) async {
        if let sidebarRefresh {
            await sidebarRefresh.task.value
            return
        }
        guard force || sidebarRefreshedAt.map({ $0.duration(to: .now) >= Self.sidebarRefreshInterval }) != false else { return }
        let attempt = UUID()
        // The catalog owns the request, so a sidebar that goes away while
        // it's in flight doesn't cancel it for the others waiting on it.
        let task = Task { [weak self] in
            guard let self else { return }
            let reporter = self.client as? any SessionActivityClient
            async let reported = try? reporter?.sessionActivity()
            await self.refresh()
            let statuses = await reported
            // A reset since it started forgets it.
            guard self.sidebarRefresh?.id == attempt, !Task.isCancelled else { return }
            self.sidebarActivity = statuses ?? [:]
            self.sidebarRefreshedAt = .now
            self.sidebarRefresh = nil
        }
        sidebarRefresh = (attempt, task)
        await task.value
    }

    /// Loads the catalog, superseding a load in progress.
    func load() async {
        let attempt = UUID(); generation = attempt
        loading = true; error = nil
        defer { if generation == attempt { loading = false } }
        do {
            // A session deleted while the list is read mustn't come back. A
            // list read across more deletions than are remembered is read again.
            var catalog: [SessionExcerpt]
            repeat {
                let mark = deleted.mark
                catalog = try await TemporarySessions.shared.catalog(client: client)
                guard generation == attempt, !Task.isCancelled else { return }
                if deleted.covers(mark) { break }
            } while true
            sessions = catalog.filter { !deleted.contains($0.id) }
            loaded = true
        } catch {
            guard generation == attempt, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}
