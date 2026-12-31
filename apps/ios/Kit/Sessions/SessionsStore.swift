import Foundation
import KitClient
import Observation
import Synchronization

/// What the Sessions list asks of a server.
protocol SessionsNetwork: Sendable {
    /// The server's sessions, asked for in the attention order. A server that
    /// predates the order lists them unordered and without their activity.
    func sessionsByAttention(on server: SavedServer) async throws -> AttentionListing
    /// Which sessions are working or awaiting a response; the rest are idle.
    /// Asked only of a server that predates the attention order.
    func activity(on server: SavedServer) async throws -> [String: SessionTabStatus]
    func catalog(on server: SavedServer) -> (any SessionCatalogWatchingClient)?
    func attentionDetail(on server: SavedServer) async throws -> [String: SessionAttentionActivity]
    func snapshot(_ id: String, on server: SavedServer) async throws -> SessionExcerpt
    /// A client for one server, for screens that watch a session.
    func client(for server: SavedServer) -> any SessionService
    /// What hears which sessions the server deletes (ADR 0089).
    func deletions(on server: SavedServer) -> any SessionDeletionWatchingClient
}

/// Reaches servers with the device tokens in the Keychain. One client is
/// kept per server, so its verified transport is reused between requests.
final class LiveSessionsNetwork: SessionsNetwork {
    private let tokens: any DeviceTokenStore
    /// Clients by server name and address.
    private let clients = Mutex<[String: ServerClient]>([:])

    init(tokens: any DeviceTokenStore = KeychainDeviceTokens()) {
        self.tokens = tokens
    }

    func client(for server: SavedServer) -> any SessionService {
        resolvedClient(for: server)
    }

    private func resolvedClient(for server: SavedServer) -> ServerClient {
        let key = server.name + "\u{1F}" + server.address
        return clients.withLock { clients in
            if let client = clients[key] { return client }
            let client = PairedServers.client(for: server, tokens: tokens)
            clients[key] = client
            return client
        }
    }

    func sessionsByAttention(on server: SavedServer) async throws -> AttentionListing {
        try await resolvedClient(for: server).sessionsByAttention()
    }

    func activity(on server: SavedServer) async throws -> [String: SessionTabStatus] {
        try await resolvedClient(for: server).sessionActivity()
    }

    func catalog(on server: SavedServer) -> (any SessionCatalogWatchingClient)? { resolvedClient(for: server) }

    func attentionDetail(on server: SavedServer) async throws -> [String: SessionAttentionActivity] {
        try await resolvedClient(for: server).sessionActivityByAttention()
    }

    func snapshot(_ id: String, on server: SavedServer) async throws -> SessionExcerpt {
        try await resolvedClient(for: server).snapshot(id)
    }
}

extension SessionsNetwork {
    func catalog(on server: SavedServer) -> (any SessionCatalogWatchingClient)? { nil }
    func attentionDetail(on server: SavedServer) async throws -> [String: SessionAttentionActivity] {
        throw SessionActivityDetailNotServed()
    }

    func deletions(on server: SavedServer) -> any SessionDeletionWatchingClient { client(for: server) }
}

/// When this iPhone last showed each session, so the list can mark sessions
/// that changed since, and which sessions were last seen working, so one
/// whose turn ends while it isn't on screen is marked finished, as a Mac tab
/// is. A server's sessions all count as seen the first time it's listed, so
/// pairing doesn't mark every old session as new.
final class SeenSessions {
    private let defaults: UserDefaults
    private static let seenKey = "sessions.seen"
    private static let listedKey = "sessions.listedServers"
    private static let workingKey = "sessions.working"
    /// When each finished session was noticed finishing.
    private static let finishedKey = "sessions.finishedAt"
    /// Finished sessions as kept before their times were.
    private static let finishedSetKey = "sessions.finished"
    /// When each session was last shown, by `server␟session`.
    private var seen: [String: Double]
    private var listed: Set<String>
    /// Sessions last listed working or waiting on the user.
    private var working: Set<String>
    /// Sessions whose turn ended while they weren't on screen, with when
    /// this iPhone noticed; zero for ones kept before the time was.
    private var finished: [String: Double]

    init(defaults: UserDefaults = SharedStorage.defaults) {
        self.defaults = defaults
        seen = defaults.dictionary(forKey: Self.seenKey) as? [String: Double] ?? [:]
        listed = Set(defaults.stringArray(forKey: Self.listedKey) ?? [])
        working = Set(defaults.stringArray(forKey: Self.workingKey) ?? [])
        finished = defaults.dictionary(forKey: Self.finishedKey) as? [String: Double] ?? [:]
        // Marks kept before their times were join the others, as when the
        // app's own were moved into the group beside newer ones.
        if let older = defaults.stringArray(forKey: Self.finishedSetKey) {
            for id in older where finished[id] == nil { finished[id] = 0 }
            // Kept in the new form before the old one is let go.
            defaults.set(finished, forKey: Self.finishedKey)
            defaults.removeObject(forKey: Self.finishedSetKey)
        }
    }

    private func save() {
        defaults.set(seen, forKey: Self.seenKey)
        defaults.set(listed.sorted(), forKey: Self.listedKey)
        defaults.set(working.sorted(), forKey: Self.workingKey)
        defaults.set(finished, forKey: Self.finishedKey)
    }

    private static func key(_ id: SessionIdentity) -> String { id.server + "\u{1F}" + id.session }

    /// Whether the session finished, or changed, after it was last shown.
    func isUnseen(_ id: SessionIdentity, changed: Date?) -> Bool {
        if finished[Self.key(id)] != nil { return true }
        guard let changed else { return false }
        guard let shown = seen[Self.key(id)] else { return true }
        return changed.timeIntervalSince1970 > shown
    }

    /// When this iPhone noticed the session's turn end, if it's marked
    /// finished and the time is known.
    func finishedAt(_ id: SessionIdentity) -> Date? {
        guard let time = finished[Self.key(id)], time > 0 else { return nil }
        return Date(timeIntervalSince1970: time)
    }

    /// Records that a session was shown as of `date`. `working` is whether
    /// it was working or waiting on the user when it left the screen, if
    /// known, so a turn that ends afterwards marks it finished.
    func markSeen(_ id: SessionIdentity, at date: Date, working isWorking: Bool? = nil) {
        let key = Self.key(id)
        seen[key] = max(seen[key] ?? 0, date.timeIntervalSince1970)
        finished[key] = nil
        if let isWorking {
            if isWorking { working.insert(key) } else { working.remove(key) }
        }
        save()
    }

    /// Records a server's current list. The first time, every session counts
    /// as seen. A session listed idle that was last listed working is marked
    /// finished as of `now`, unless it's on screen. A session the list leaves
    /// out keeps its marks, since it may only be archived; they go when it's
    /// proven deleted (ADR 0089).
    func listed(_ server: String, sessions: [(id: String, changed: Date?, working: Bool)], at now: Date = Date(),
                showing: (String) -> Bool = { _ in false }) {
        let prefix = server + "\u{1F}"
        if !listed.contains(server) {
            for session in sessions {
                seen[prefix + session.id] = (session.changed ?? .distantPast).timeIntervalSince1970
            }
            listed.insert(server)
        }
        for session in sessions {
            let key = prefix + session.id
            if session.working {
                working.insert(key)
                finished[key] = nil
            } else if working.remove(key) != nil, !showing(session.id) {
                finished[key] = now.timeIntervalSince1970
            }
        }
        save()
    }

    /// The sessions of a server with marks, which the server is asked about
    /// when it may have deleted them.
    func sessions(on server: String) -> [String] {
        let prefix = server + "\u{1F}"
        let keys = Set(seen.keys).union(working).union(finished.keys)
        return keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.sorted()
    }

    /// Forgets a deleted session's marks.
    func forget(_ id: SessionIdentity) {
        let key = Self.key(id)
        let removed = [seen.removeValue(forKey: key) != nil, working.remove(key) != nil,
                       finished.removeValue(forKey: key) != nil]
        guard removed.contains(true) else { return }
        save()
    }

    /// Forgets a server that was removed.
    func forget(_ server: String) {
        let prefix = server + "\u{1F}"
        let stays = { (key: String) in !key.hasPrefix(prefix) }
        seen = seen.filter { stays($0.key) }
        working = working.filter(stays)
        finished = finished.filter { stays($0.key) }
        listed.remove(server)
        save()
    }
}

/// Every paired server's sessions, merged into one list: sessions that need
/// you first, the one waiting longest first; then finished replies and other
/// changes you haven't seen, the oldest first; then working sessions; then
/// the rest, latest activity first. A server that can't be reached keeps the
/// list it last gave, ordered as idle.
@MainActor @Observable
final class SessionsStore {
    struct Row: Identifiable, Equatable {
        let session: SessionExcerpt
        let server: String
        let status: SessionTabStatus
        /// The server couldn't be reached, so `status` and `preview` are as last seen.
        let stale: Bool
        let unseen: Bool
        let preview: SessionPreview?
        let changed: Date?
        /// When it started waiting on you, if its server says.
        var waitingSince: Date? = nil
        /// When this iPhone noticed its turn end, if it's marked finished.
        var finishedAt: Date? = nil

        var id: SessionIdentity { SessionIdentity(server: server, session: session.id) }
        /// Whether the row keeps a semibold title and qualifies for a preview.
        var stands: Bool { status != .idle || unseen }
    }

    /// A server whose sessions can't be listed now.
    struct Problem: Identifiable, Equatable {
        let server: String
        let state: ServerState
        /// When its sessions were last listed, if ever.
        let listedAt: Date?
        var id: String { server }
    }

    enum Filter: Hashable {
        case all
        case server(String)
    }

    private struct Listing {
        var server: SavedServer
        var sessions: [SessionExcerpt] = [] {
            didSet { titles = Dictionary(sessions.map { ($0.id, $0.title) }) { first, _ in first } }
        }
        /// Each session's title by its ID, for links that name sessions.
        private(set) var titles: [String: String] = [:]
        var activity: [String: SessionTabStatus] = [:]
        var waitingSince: [String: Date] = [:]
        var listedAt: Date?
        var catalogProblem: ServerState?
        var attentionProblem: ServerState?
        var problem: ServerState? { catalogProblem ?? attentionProblem }
    }

    private struct CachedPreview {
        let signature: String
        let preview: SessionPreview?
        let fetchedAt: Date
    }

    private var listings: [String: Listing] = [:]
    /// Server names in the order the Servers tab lists them.
    private(set) var servers: [String] = []
    private var previews: [SessionIdentity: CachedPreview] = [:]
    private var fetching: Set<SessionIdentity> = []
    private(set) var loaded = false
    /// Changes whenever a session is marked seen, so rows are read again.
    private var seenRevision = 0
    /// The session on screen, if one is. Its turn ending doesn't mark it
    /// finished, even while its changes, a file, or its scratchpad is open.
    @ObservationIgnored var onScreen: SessionIdentity?
    /// Each server's latest listing request, so an older one that answers
    /// later doesn't replace what a newer one listed.
    @ObservationIgnored private var listing: [String: UUID] = [:]
    private enum FeedMode { case checking, live, legacy }
    private struct Feed {
        let id: UUID
        let server: SavedServer
        let task: Task<Void, Never>
        let interval: Duration
        let sleep: @Sendable (Duration) async throws -> Void
        var mode: FeedMode = .checking
    }
    @MainActor private final class FeedOwner {
        weak var store: SessionsStore?
        init(_ store: SessionsStore) { self.store = store }
    }
    @ObservationIgnored private var feeds: [String: Feed] = [:]
    @ObservationIgnored private var sampling: [String: UUID] = [:]
    @ObservationIgnored private var previewing = false
    /// Each server's recently deleted sessions, so a list or preview read
    /// meanwhile doesn't bring one back. A server saved anew starts afresh.
    @ObservationIgnored private var deleted: [String: DeletionFence] = [:]
    /// Changes whenever a session is let go of, so screens showing one close.
    private(set) var deletionRevision = 0

    let network: any SessionsNetwork
    private let seen: SeenSessions
    /// Each session's composer draft, kept while its server lists it.
    let drafts: SessionDrafts
    private let now: () -> Date

    /// At most this many sessions get a preview at once.
    static let previewLimit = 12
    /// How often a working session's preview is fetched again.
    static let workingPreviewInterval: TimeInterval = 15

    init(network: any SessionsNetwork, seen: SeenSessions = SeenSessions(), drafts: SessionDrafts = SessionDrafts(),
         now: @escaping () -> Date = { Date() }) {
        self.network = network
        self.seen = seen
        self.drafts = drafts
        self.now = now
    }

    deinit { for feed in feeds.values { feed.task.cancel() } }

    static func live() -> SessionsStore { SessionsStore(network: LiveSessionsNetwork()) }

    // MARK: Reading

    var rows: [Row] {
        _ = seenRevision
        return servers.flatMap { name -> [Row] in
            guard let listing = listings[name] else { return [] }
            let stale = listing.problem != nil
            return listing.sessions.map { session in
                let id = SessionIdentity(server: name, session: session.id)
                let changed = SessionFormat.date(session.lastActivity ?? session.date)
                let status = listing.activity[session.id] ?? .idle
                let unseen = seen.isUnseen(id, changed: changed)
                let preview = (status != .idle || unseen) ? previews[id]?.preview : nil
                return Row(session: session, server: name, status: status, stale: stale, unseen: unseen,
                           preview: preview, changed: changed, waitingSince: listing.waitingSince[session.id],
                           finishedAt: seen.finishedAt(id))
            }
        }
        .sorted(by: Self.precedes)
    }

    /// The order across servers: sessions waiting on you, the one waiting
    /// longest first; then idle ones with something you haven't seen,
    /// finished replies first, the oldest first; then working ones; then
    /// the rest, latest activity first. A stale row's status is only as last
    /// seen, so it's ordered as idle. Sessions with the same ID on two
    /// servers fall back to the server's name.
    static func precedes(_ a: Row, _ b: Row) -> Bool {
        let first = group(a), second = group(b)
        if first != second { return first < second }
        if first == .unseen {
            // Finished replies by when this iPhone noticed them, then other
            // changes by the server's time, the oldest first, as sessions
            // waiting on you are; the two clocks aren't compared.
            switch (a.finishedAt, b.finishedAt) {
            case let (aTime?, bTime?) where aTime != bTime: return aTime < bTime
            case (.some, nil): return true
            case (nil, .some): return false
            default:
                let aTime = a.changed ?? .distantPast, bTime = b.changed ?? .distantPast
                if aTime != bTime { return aTime < bTime }
                if a.session.id != b.session.id { return a.session.id < b.session.id }
                return a.server < b.server
            }
        }
        let aKey = key(a), bKey = key(b)
        if AttentionOrder.precedes(aKey, bKey) { return true }
        if AttentionOrder.precedes(bKey, aKey) { return false }
        return a.server < b.server
    }

    /// The groups the list is ordered in, first to last.
    enum Group: Int, Comparable {
        case waiting, unseen, working, idle
        static func < (a: Group, b: Group) -> Bool { a.rawValue < b.rawValue }
    }

    static func group(_ row: Row) -> Group {
        if row.stale { return .idle }
        return switch row.status {
        case .awaitingResponse: .waiting
        case .running: .working
        case .idle: row.unseen ? .unseen : .idle
        }
    }

    private static func key(_ row: Row) -> AttentionOrder.Key {
        let status = row.stale ? .idle : row.status
        return AttentionOrder.Key(status: status, waitingSince: status == .awaitingResponse ? row.waitingSince : nil,
                                  updated: row.changed, id: row.session.id)
    }

    /// Every row, latest activity first, for what follows recent work
    /// rather than what needs you, such as a new session's server and folder.
    var recentRows: [Row] {
        rows.sorted { ($0.changed ?? .distantPast) > ($1.changed ?? .distantPast) }
    }

    var filterChoices: [Filter] {
        servers.count > 1 ? [.all] + servers.map(Filter.server) : [.all]
    }

    struct ListItem: Identifiable {
        let row: Row
        let parentTitle: String?
        var id: SessionIdentity { row.id }
    }

    struct Sections {
        let waiting: [Row]
        let others: [ListItem]
        var isEmpty: Bool { waiting.isEmpty && others.isEmpty }
    }

    func sections(_ filter: Filter) -> Sections {
        let visible = rows.filter { filter == .all || filter == .server($0.server) }
        // Waiting sessions form a flat prefix. Only the remaining sessions
        // can parent another row, and only on the same server.
        let waiting = visible.prefix { Self.group($0) == .waiting }
        let rest = visible.dropFirst(waiting.count)
        let byID = Dictionary(rest.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func parent(of row: Row) -> Row? {
            guard let id = row.session.parentSessionID else { return nil }
            return byID[SessionIdentity(server: row.server, session: id)]
        }

        // Resolve visible roots once. A broken link ends a family; a cycle
        // stops at the last distinct ancestor rather than looping forever.
        var rootOf: [SessionIdentity: SessionIdentity] = [:]
        for row in rest where rootOf[row.id] == nil {
            var chain: Set = [row.id]
            var ancestor = row
            while let next = parent(of: ancestor), chain.insert(next.id).inserted {
                ancestor = next
                if rootOf[next.id] != nil { break }
            }
            let root = rootOf[ancestor.id] ?? ancestor.id
            for id in chain { rootOf[id] = root }
        }

        // The first member ranks the family. Only the root jumps the
        // queue: descendants share one indent and keep their priority.
        var families: [SessionIdentity: [ListItem]] = [:]
        var roots: [SessionIdentity] = []
        for row in rest {
            guard let root = rootOf[row.id], let head = byID[root] else { continue }
            if families[root] == nil {
                roots.append(root)
                families[root] = [ListItem(row: head, parentTitle: nil)]
            }
            if row.id != root {
                families[root, default: []].append(ListItem(row: row, parentTitle: parent(of: row)?.session.title))
            }
        }
        return Sections(waiting: Array(waiting), others: roots.flatMap { families[$0] ?? [] })
    }

    var problems: [Problem] {
        servers.compactMap { name in
            guard let listing = listings[name], let problem = listing.problem else { return nil }
            return Problem(server: name, state: problem, listedAt: listing.listedAt)
        }
    }

    func server(named name: String) -> SavedServer? { listings[name]?.server }

    /// The title of a session its server lists, or nil for one it doesn't.
    func title(of id: SessionIdentity) -> String? {
        listings[id.server]?.titles[id.session]
    }

    // MARK: Loading

    private func reconcile(_ saved: [SavedServer]) {
        servers = saved.map(\.name)
        for (name, feed) in feeds where !saved.contains(feed.server) { stopFeed(name) }
        for server in saved where listings[server.name]?.server != server {
            listings[server.name] = Listing(server: server)
            listing[server.name] = nil
            deleted[server.name] = nil
            drafts.repointed(server.name)
        }
        for name in listings.keys where !servers.contains(name) {
            listings[name] = nil
            listing[name] = nil
            deleted[name] = nil
            seen.forget(name)
            drafts.forget(name)
        }
    }

    /// A foreground feed belongs to a saved address, not to a poll or row.
    /// Changing one route leaves all other servers' feeds alone.
    func configureFeeds(_ saved: [SavedServer], interval: Duration = .seconds(10),
                        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        reconcile(saved)
        if saved.isEmpty { loaded = true }
        for server in saved where feeds[server.name] == nil { startFeed(server, interval: interval, sleep: sleep) }
    }

    private func startFeed(_ server: SavedServer, interval: Duration,
                           sleep: @escaping @Sendable (Duration) async throws -> Void) {
        let id = UUID(), owner = FeedOwner(self), network = self.network
        // A manual list begun before subscribing is no longer authoritative.
        listing[server.name] = nil
        let task = Task {
            await Self.runFeed(owner, network: network, server, id: id, interval: interval, sleep: sleep)
        }
        feeds[server.name] = Feed(id: id, server: server, task: task, interval: interval, sleep: sleep)
    }

    func stopFeeds() { for name in Array(feeds.keys) { stopFeed(name) } }

    private func stopFeed(_ name: String) {
        feeds.removeValue(forKey: name)?.task.cancel()
        listing[name] = nil
        sampling[name] = nil
    }

    private func ownsFeed(_ server: SavedServer, _ id: UUID) -> Bool {
        !Task.isCancelled && feeds[server.name]?.id == id && listings[server.name]?.server == server
    }

    private static func runFeed(_ owner: FeedOwner, network: any SessionsNetwork, _ server: SavedServer, id: UUID,
                                interval: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) async {
        let name = server.name
        if let catalog = network.catalog(on: server) {
            // Confirm detail before opening SSE: older servers keep exactly
            // their previous poll, not an unused catalog subscription.
            while owner.store?.ownsFeed(server, id) == true {
                do {
                    let attention = try await network.attentionDetail(on: server)
                    guard owner.store?.ownsFeed(server, id) == true else { return }
                    owner.store?.applyAttention(attention, on: server, markSeen: false)
                    owner.store?.feeds[name]?.mode = .live
                    await withTaskGroup(of: Void.self) { group in
                        group.addTask { await followCatalog(owner, catalog, on: server, id: id, sleep: sleep) }
                        group.addTask {
                            while !Task.isCancelled {
                                do { try await sleep(interval) } catch { return }
                                if await owner.store?.sampleAttention(server, id: id) != true { return }
                                await owner.store?.fetchPreviews()
                            }
                        }
                        // Only cancellation or a missing capability ends a child.
                        await group.next()
                        group.cancelAll()
                    }
                    break
                } catch is SessionActivityDetailNotServed {
                    break
                } catch {
                    guard owner.store?.ownsFeed(server, id) == true else { return }
                    owner.store?.attentionFailed(error, on: name)
                    do { try await sleep(interval) } catch { return }
                }
            }
        }
        guard owner.store?.ownsFeed(server, id) == true else { return }
        owner.store?.feeds[name]?.mode = .legacy
        while owner.store?.ownsFeed(server, id) == true {
            if owner.store?.listing[name] == nil { await owner.store?.list(server) }
            owner.store?.finishLoading()
            await owner.store?.fetchPreviews()
            do { try await sleep(interval) } catch { return }
        }
    }

    private static func followCatalog(_ owner: FeedOwner, _ catalog: any SessionCatalogWatchingClient,
                                      on server: SavedServer, id: UUID,
                                      sleep: @escaping @Sendable (Duration) async throws -> Void) async {
        let floor = Duration.seconds(1), ceiling = Duration.seconds(30)
        var delay = floor
        while owner.store?.ownsFeed(server, id) == true {
            let started = ContinuousClock.now
            do {
                try await catalog.watchSessionCatalog { event in
                    guard case .changed = event else {
                        await owner.store?.receiveDelta(event, on: server, id: id)
                        return
                    }
                    // The transport awaits this callback before delivering another
                    // record, so no delta can be overwritten by a late snapshot.
                    var readDelay = floor
                    while await owner.store?.ownsFeed(server, id) == true {
                        if await owner.store?.readCatalog(catalog, on: server, id: id) != false { return }
                        do { try await sleep(readDelay) } catch { return }
                        readDelay = min(readDelay * 2, ceiling)
                    }
                }
            } catch is SessionCatalogNotServed { return }
            catch {
                guard owner.store?.ownsFeed(server, id) == true else { return }
                owner.store?.catalogFailed(error, on: server.name)
            }
            if started.duration(to: .now) >= ceiling { delay = floor }
            do { try await sleep(delay) } catch { return }
            delay = min(delay * 2, ceiling)
        }
    }

    private func catalogFailed(_ error: any Error, on name: String) {
        listings[name]?.catalogProblem = ServerState.from(error, at: now())
        finishLoading()
    }

    private func attentionFailed(_ error: any Error, on name: String) {
        listings[name]?.attentionProblem = ServerState.from(error, at: now())
        finishLoading()
    }

    /// Returns false to retry a failed or overrun baseline on this stream.
    private func readCatalog(_ catalog: any SessionCatalogWatchingClient, on server: SavedServer, id: UUID) async -> Bool {
        let name = server.name
        let mark = fence(name).mark
        do {
            let snapshot = try await catalog.sessions()
            guard ownsFeed(server, id) else { return true }
            let recent = fence(name)
            guard recent.covers(mark) else { return false }
            listings[name]?.sessions = snapshot.filter { !recent.contains($0.id) }
            listings[name]?.catalogProblem = nil
            listings[name]?.listedAt = now()
            if listings[name]?.attentionProblem == nil { recordSeen(on: name) }
            finishLoading()
            await fetchPreviews()
            return true
        } catch {
            guard ownsFeed(server, id) else { return true }
            catalogFailed(error, on: name)
            return false
        }
    }

    private func receiveDelta(_ event: SessionCatalogEvent, on server: SavedServer, id: UUID) {
        guard ownsFeed(server, id) else { return }
        let name = server.name
        switch event {
        case .changed: break
        case .created(let session), .updated(let session):
            guard !wasDeleted(SessionIdentity(server: name, session: session.id)) else { return }
            if let index = listings[name]?.sessions.firstIndex(where: { $0.id == session.id }) {
                if listings[name]?.sessions[index] != session { listings[name]?.sessions[index] = session }
            } else { listings[name]?.sessions.append(session) }
        case .deleted(let id):
            // Catalog removal is not durable deletion confirmation.
            listings[name]?.sessions.removeAll { $0.id == id }
        }
    }

    /// Returns false only when the server no longer confirms the capability.
    private func sampleAttention(_ server: SavedServer, id: UUID) async -> Bool {
        let name = server.name
        guard ownsFeed(server, id), sampling[name] == nil else { return true }
        let request = UUID()
        let mark = fence(name).mark
        sampling[name] = request
        defer { if sampling[name] == request { sampling[name] = nil } }
        do {
            let detail = try await network.attentionDetail(on: server)
            guard ownsFeed(server, id), feeds[name]?.mode == .live, fence(name).covers(mark) else { return true }
            applyAttention(detail, on: server, markSeen: true)
        } catch is SessionActivityDetailNotServed { return false }
        catch {
            if ownsFeed(server, id) { listings[name]?.attentionProblem = ServerState.from(error, at: now()) }
        }
        return true
    }

    private func applyAttention(_ detail: [String: SessionAttentionActivity], on server: SavedServer, markSeen: Bool) {
        let name = server.name
        let current = detail.filter { !fence(name).contains($0.key) }
        listings[name]?.activity = current.mapValues(\.status)
        listings[name]?.waitingSince = current.compactMapValues(\.waitingSince)
        listings[name]?.attentionProblem = nil
        if markSeen, listings[name]?.listedAt != nil {
            recordSeen(on: name)
            if listings[name]?.catalogProblem == nil { listings[name]?.listedAt = now() }
        }
    }

    private func recordSeen(on name: String) {
        guard let entry = listings[name] else { return }
        seen.listed(name, sessions: entry.sessions.map {
            ($0.id, SessionFormat.date($0.lastActivity ?? $0.date), entry.activity[$0.id, default: .idle] != .idle)
        }, at: now(), showing: { self.onScreen == SessionIdentity(server: name, session: $0) })
    }

    private func finishLoading() {
        if !loaded {
            loaded = servers.allSatisfy { listings[$0]?.listedAt != nil || listings[$0]?.problem != nil }
        }
    }

    /// Pull-to-refresh samples attention on live feeds and lists legacy servers.
    func refresh(_ saved: [SavedServer]) async {
        reconcile(saved)
        await withTaskGroup(of: Void.self) { group in
            for server in saved { group.addTask { await self.refreshServer(server) } }
        }
        finishLoading()
        await fetchPreviews()
    }

    func retry(_ name: String) async {
        guard let server = listings[name]?.server else { return }
        await refreshServer(server)
        finishLoading()
        await fetchPreviews()
    }

    private func refreshServer(_ server: SavedServer) async {
        if let feed = feeds[server.name], feed.mode != .legacy {
            if feed.mode == .live { _ = await sampleAttention(server, id: feed.id) }
            else if listings[server.name]?.attentionProblem != nil {
                stopFeed(server.name)
                listings[server.name]?.attentionProblem = nil
                startFeed(server, interval: feed.interval, sleep: feed.sleep)
            }
        } else { await list(server) }
    }

    private func list(_ server: SavedServer) async {
        let network = self.network
        guard !Task.isCancelled, listings[server.name]?.server == server else { return }
        let request = UUID()
        listing[server.name] = request
        defer { if listing[server.name] == request { listing[server.name] = nil } }
        do {
            var list: [SessionExcerpt]
            var statuses: [String: SessionTabStatus] = [:]
            var since: [String: Date] = [:]
            let mark = fence(server.name).mark
            switch try await network.sessionsByAttention(on: server) {
            case .ordered(let listed):
                list = listed.map(\.session)
                for entry in listed where entry.status != .idle {
                    statuses[entry.session.id] = entry.status
                    since[entry.session.id] = entry.waitingSince
                }
            case .unordered(let sessions):
                list = sessions
                statuses = try await network.activity(on: server)
            }
            guard !Task.isCancelled, listings[server.name]?.server == server, listing[server.name] == request else { return }
            // A list read across more deletions than are remembered is
            // dropped; the next one replaces it.
            let recent = fence(server.name)
            guard recent.covers(mark) else { return }
            let name = server.name
            list.removeAll { recent.contains($0.id) }
            listings[server.name]?.sessions = list
            listings[server.name]?.activity = statuses
            listings[server.name]?.waitingSince = since
            listings[server.name]?.listedAt = now()
            listings[name]?.catalogProblem = nil
            listings[name]?.attentionProblem = nil
            recordSeen(on: name)
        } catch {
            guard !Task.isCancelled, !isCancellation(error), listings[server.name]?.server == server, listing[server.name] == request else { return }
            listings[server.name]?.catalogProblem = ServerState.from(error, at: now())
        }
    }

    /// Fetches a snapshot for each standing row whose preview is missing or
    /// out of date, in the list's order, a few at a time.
    private func fetchPreviews() async {
        guard !previewing, !Task.isCancelled else { return }
        let date = now()
        let due = rows.filter { $0.stands && !$0.stale }.prefix(Self.previewLimit).filter { row in
            guard !fetching.contains(row.id) else { return false }
            guard let cached = previews[row.id], cached.signature == signature(row) else { return true }
            return row.status == .running && date.timeIntervalSince(cached.fetchedAt) >= Self.workingPreviewInterval
        }
        guard !due.isEmpty else { return }
        previewing = true
        fetching.formUnion(due.map(\.id))
        defer {
            previewing = false
            fetching.subtract(due.map(\.id))
        }
        let network = self.network
        let requests = due.compactMap { row in listings[row.server].map { (row.id, signature(row), $0.server) } }
        let marks = Dictionary(requests.map { ($0.2.name, fence($0.2.name).mark) }) { first, _ in first }
        await withTaskGroup(of: (SessionIdentity, String, SessionPreview??).self) { group in
            var pending = requests[...]
            func next() {
                guard let (id, signature, server) = pending.popFirst() else { return }
                group.addTask {
                    let snapshot = try? await network.snapshot(id.session, on: server)
                    return (id, signature, snapshot.map(SessionPreview.from))
                }
            }
            for _ in 0..<3 { next() }
            for await (id, signature, preview) in group {
                // A preview read across a deletion of its session, or across
                // more deletions than are remembered, is dropped.
                guard !Task.isCancelled else { return }
                if let preview, let mark = marks[id.server], fence(id.server).covers(mark), !wasDeleted(id) {
                    previews[id] = CachedPreview(signature: signature, preview: preview, fetchedAt: now())
                }
                next()
            }
        }
    }

    private func signature(_ row: Row) -> String {
        "\(row.session.lastActivity ?? row.session.date)|\(row.status)"
    }

    // MARK: Seen

    /// Records that a session was shown as of its latest change. `working`
    /// is whether the screen saw it working or waiting on the user, if known.
    /// It counts only when the screen is ahead of the list, as when a message
    /// was just sent from it; otherwise what the list last saw stands, since
    /// a screen that hasn't caught up could undo a turn the list saw start
    /// or end.
    func markSeen(_ id: SessionIdentity, changed: Date? = nil, working: Bool? = nil) {
        markSeen(claim(id), changed: changed, working: working)
    }

    /// Marks the claimed session seen, as `markSeen(_:changed:working:)`
    /// does, unless it was deleted since the claim was taken: a screen
    /// closing after its session was deleted marks nothing.
    func markSeen(_ claim: SessionClaim, changed: Date? = nil, working: Bool? = nil) {
        let id = claim.id
        guard !claim.released, !wasDeleted(id) else { return }
        let latest = rows.first { $0.id == id }?.changed
        let ahead = changed.map { shown in latest.map { shown > $0 } ?? true } ?? false
        seen.markSeen(id, at: max(changed ?? .distantPast, latest ?? .distantPast), working: ahead ? working : nil)
        seenRevision += 1
    }

    // MARK: Deletion

    /// The server's fence, kept so marks taken from it stay comparable.
    private func fence(_ server: String) -> DeletionFence {
        if let fence = deleted[server] { return fence }
        let fence = DeletionFence()
        deleted[server] = fence
        return fence
    }

    /// A claim on the session's draft and marks for something that may
    /// write them late, released when the session is let go of.
    func claim(_ id: SessionIdentity) -> SessionClaim { drafts.claim(id) }

    /// Whether the session was let go of, as far as the store remembers.
    func wasDeleted(_ id: SessionIdentity) -> Bool { fence(id.server).contains(id.session) }

    /// Lets go of a deleted session (ADR 0089): its row, preview, marks, and
    /// draft, and, through `deletionRevision`, any screen showing it. This
    /// iPhone's own deletion and a server's notice both come here, in either
    /// order, so letting go twice changes nothing.
    func letGo(_ id: SessionIdentity) {
        guard deleted[id.server, default: DeletionFence()].record(id.session) else { return }
        listings[id.server]?.sessions.removeAll { $0.id == id.session }
        listings[id.server]?.activity[id.session] = nil
        listings[id.server]?.waitingSince[id.session] = nil
        previews[id] = nil
        seen.forget(id)
        drafts.forget(id)
        deletionRevision += 1
    }

    /// The sessions on a server this iPhone keeps anything for: those listed
    /// as persistent, and those with a draft or marks, which outlast the app.
    func knownSessions(on server: String) -> [String] {
        let listed = listings[server]?.sessions.filter { $0.isTemporary != true }.map(\.id) ?? []
        return Set(listed + drafts.sessions(on: server) + seen.sessions(on: server)).sorted()
    }

    /// Hears which sessions each server deletes, until cancelled, and lets
    /// go of them. A notice for a server since removed or pointed elsewhere
    /// is ignored.
    func watchDeletions(_ saved: [SavedServer], retry: Duration = .seconds(1)) async {
        let network = self.network
        await withTaskGroup(of: Void.self) { group in
            for server in saved {
                let client = network.deletions(on: server)
                group.addTask {
                    _ = await SessionDeletionWatch.run(client: client, known: { [weak self] in
                        await MainActor.run { self?.knownSessions(on: server.name) ?? [] }
                    }, deleted: { [weak self] ids in
                        await MainActor.run { self?.sessionsDeleted(ids, on: server) }
                    }, floor: retry)
                }
            }
        }
    }

    /// Lets go of sessions a server deleted, if it's still the server saved
    /// under its name.
    func sessionsDeleted(_ ids: [String], on server: SavedServer) {
        guard listings[server.name]?.server == server else { return }
        for id in ids { letGo(SessionIdentity(server: server.name, session: id)) }
    }
}
