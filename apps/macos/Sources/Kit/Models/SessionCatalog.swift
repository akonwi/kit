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
    private enum Feed { case idle, subscribing, streaming, legacy }
    private var feed: Feed = .idle
    @ObservationIgnored private var unsupportedInstance: String?
    @ObservationIgnored private var subscription: (id: UUID, instance: String, task: Task<Void, Never>)?
    @ObservationIgnored private var snapshot: (id: UUID, task: Task<Void, Never>)?
    private let temporary: TemporarySessions
    private let sleep: @Sendable (Duration) async throws -> Void
    private let sidebarInterval: Duration
    private static let retryFloor: Duration = .seconds(1)
    private static let retryCeiling: Duration = .seconds(30)
    /// Sessions recently deleted, so a list read meanwhile leaves them out.
    private var deleted = DeletionFence()
    private(set) var sidebarActivity: [String: SessionTabStatus] = [:]
    @ObservationIgnored private var sidebarRefresh: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var sidebarRefreshedAt: ContinuousClock.Instant?
    static let sidebarRefreshInterval: Duration = .seconds(15)

    init(client: any SessionClient, temporary: TemporarySessions = .shared,
         sidebarInterval: Duration = SessionCatalog.sidebarRefreshInterval,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.client = client
        self.temporary = temporary
        self.sidebarInterval = sidebarInterval
        self.sleep = sleep
    }

    deinit {
        subscription?.task.cancel()
        snapshot?.task.cancel()
        sidebarRefresh?.task.cancel()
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
        guard !deleted.contains(session.id) else { return }
        // The create reply can arrive after a newer catalog event for the ID.
        guard session.isTemporary == true || canPoll || feed == .idle || (feed == .subscribing && !loaded) else { return }
        sessions.removeAll { $0.id == session.id }
        sessions.insert(session, at: 0)
        if feed == .streaming { sessions = SessionLauncher.recent(sessions) }
    }

    /// Forgets the catalog, as when its server's name is pointed at another
    /// home, superseding a load in progress.
    func reset() {
        disconnect()
        unsupportedInstance = nil
        sessions = []
        loaded = false
        error = nil
        deleted = DeletionFence()
        sidebarActivity = [:]
    }

    private var canPoll: Bool { feed == .legacy || !(client is any SessionCatalogWatchingClient) }

    /// One subscription per verified server instance, shared by every window.
    func connect(instance: String, restarted: Bool = false) {
        guard let watcher = client as? any SessionCatalogWatchingClient else {
            if restarted { cancelRead() }
            if restarted || !loaded { _ = beginRead() }
            return
        }
        guard subscription?.instance != instance else { return }
        if unsupportedInstance == instance {
            let needsSnapshot = feed != .legacy || !loaded
            feed = .legacy
            if needsSnapshot { _ = beginRead() }
            return
        }
        disconnect()
        unsupportedInstance = nil
        feed = .subscribing
        let id = UUID(), sleep = self.sleep
        let task = Task { [weak self] in
            var delay = Self.retryFloor
            while !Task.isCancelled {
                let started = ContinuousClock.now
                do {
                    try await watcher.watchSessionCatalog { [weak self] event in
                        await self?.receive(event, subscriptionID: id)
                    }
                } catch is SessionCatalogNotServed {
                    guard let self, self.subscription?.id == id, !Task.isCancelled else { return }
                    // Remember this answer until a new instance or route.
                    self.unsupportedInstance = instance
                    self.subscription = nil
                    self.feed = .legacy
                    _ = self.beginRead()
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    if let self, self.subscription?.id == id, !self.loaded {
                        self.error = error.localizedDescription
                    }
                }
                guard self?.subscription?.id == id, !Task.isCancelled else { return }
                self?.feed = .subscribing
                self?.cancelRead()
                if started.duration(to: .now) >= Self.retryCeiling { delay = Self.retryFloor }
                do { try await sleep(delay) } catch { return }
                delay = min(delay * 2, Self.retryCeiling)
            }
        }
        subscription = (id, instance, task)
    }

    func disconnect() {
        subscription?.task.cancel()
        subscription = nil
        feed = .idle
        cancelRead()
        sidebarRefresh?.task.cancel()
        sidebarRefresh = nil
        sidebarRefreshedAt = nil
    }

    private func receive(_ event: SessionCatalogEvent, subscriptionID id: UUID) async {
        guard subscription?.id == id, !Task.isCancelled else { return }
        if case .changed = event {
            // Only the watcher may read until a new baseline is installed.
            feed = .subscribing
            // A read begun before this invalidation isn't a valid baseline.
            cancelRead()
            var delay = Self.retryFloor
            repeat {
                await beginRead()?.value
                guard subscription?.id == id, !Task.isCancelled else { return }
                if error == nil {
                    feed = .streaming
                    return
                }
                do { try await sleep(delay) } catch { return }
                delay = min(delay * 2, Self.retryCeiling)
            } while subscription?.id == id && !Task.isCancelled
            return
        }
        // The client awaits each callback before consuming the next SSE
        // record. Let the current list commit first, then apply the delta.
        while subscription?.id == id, !Task.isCancelled, let snapshot { await snapshot.task.value }
        guard subscription?.id == id, !Task.isCancelled else { return }
        switch event {
        case .changed: break
        case .created(let session), .updated(let session):
            guard !deleted.contains(session.id) else { return }
            upsert(session)
        case .deleted(let id):
            // Inventory only. Durable deletion confirmation owns cleanup.
            if let index = sessions.firstIndex(where: { $0.id == id }) { sessions.remove(at: index) }
        }
    }

    private func upsert(_ session: SessionExcerpt) {
        var next = sessions
        if let index = next.firstIndex(where: { $0.id == session.id }) {
            guard next[index] != session else { return }
            next.remove(at: index)
        }
        // Snapshots already put rows in recency order. Find the new row's
        // position without reparsing dates and sorting the whole catalog.
        let date = SessionLauncher.recency(session)
        var lower = 0, upper = next.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            let other = SessionLauncher.recency(next[mid])
            if date > other || (date == other && session.id < next[mid].id) { upper = mid }
            else { lower = mid + 1 }
        }
        next.insert(session, at: lower)
        sessions = next
    }

    /// Opening another window or picker does not re-list a watched catalog.
    func refreshOnOpen() async {
        if canPoll { await refresh() }
    }

    /// Explicit reloads still read the server, after the subscription opens.
    func refresh() async {
        guard canPoll || feed == .streaming else { return }
        if let task = beginRead() {
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
    }

    /// Visible sidebars share the last sample and at most one request per
    /// server. A retry can bypass the interval, not a request in flight: it
    /// waits for that one, as every other caller does.
    func refreshSidebar(force: Bool = false) async {
        if let sidebarRefresh {
            await sidebarRefresh.task.value
            return
        }
        guard force || sidebarRefreshedAt.map({ $0.duration(to: .now) >= sidebarInterval }) != false else { return }
        let attempt = UUID()
        // The catalog owns the request, so a sidebar that goes away while
        // it's in flight doesn't cancel it for the others waiting on it.
        let task = Task { [weak self] in
            guard let self else { return }
            let reporter = self.client as? any SessionActivityClient
            async let reported = try? reporter?.sessionActivity()
            if force || self.canPoll {
                await self.refresh()
            } else if self.feed == .streaming && self.loaded {
                await self.beginRead(temporaryOnly: true)?.value
            }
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

    func load() async { await refresh() }

    private func cancelRead() {
        snapshot?.task.cancel()
        snapshot = nil
        loading = false
    }

    /// All list reads and temporary refreshes share one publication lane.
    private func beginRead(temporaryOnly: Bool = false) -> Task<Void, Never>? {
        guard snapshot == nil else { return nil }
        let temporaryIDs = temporary.ids(on: serverID)
        guard !temporaryOnly || !temporaryIDs.isEmpty else { return nil }
        let id = UUID()
        if !temporaryOnly { loading = true; error = nil }
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.snapshot?.id == id {
                    self.snapshot = nil
                    if !temporaryOnly { self.loading = false }
                }
            }
            do {
                // If the durable deletion fence overflowed during a read,
                // read again before publishing anything from it.
                repeat {
                    try Task.checkCancellation()
                    let mark = self.deleted.mark
                    let listed = temporaryOnly ? [] : try await self.client.sessions()
                    try Task.checkCancellation()
                    let temps = try await self.temporary.summaries(temporaryIDs, client: self.client)
                    guard self.snapshot?.id == id, !Task.isCancelled else { return }
                    guard self.deleted.covers(mark) else { continue }
                    let persisted = temporaryOnly ? self.sessions.filter { $0.isTemporary != true } : listed
                    // A temporary session created during this read was not
                    // among the references it requested.
                    let newTemporaryIDs = self.temporary.ids(on: self.serverID).subtracting(temporaryIDs)
                    let added = self.sessions.filter { $0.isTemporary == true && newTemporaryIDs.contains($0.id) }
                    let replaced = temporaryIDs.union(newTemporaryIDs)
                    let entries = persisted.filter { !replaced.contains($0.id) } + temps + added
                    let current = entries.filter { !self.deleted.contains($0.id) }
                    self.sessions = self.canPoll ? current : SessionLauncher.recent(current)
                    if !temporaryOnly { self.loaded = true; self.error = nil }
                    return
                } while true
            } catch {
                guard self.snapshot?.id == id, !Task.isCancelled, !temporaryOnly else { return }
                self.error = error.localizedDescription
            }
        }
        snapshot = (id, task)
        return task
    }
}
