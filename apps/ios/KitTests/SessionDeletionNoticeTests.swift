import Foundation
import KitClient
import Testing
@testable import Kit

private let docs = "session_" + String(repeating: "a", count: 32)
private let api = "session_" + String(repeating: "b", count: 32)
private let notes = "session_" + String(repeating: "c", count: 32)

/// Answers each connection of a deletion watch from a script, then reports
/// that the server predates the notices so the watch ends.
private actor ScriptedDeletions: SessionDeletionWatchingClient {
    nonisolated let serverID: String
    nonisolated let isDemo = false
    enum Connection { case proves([String]), fails }
    private var connections: [Connection]
    private(set) var asked: [[String]] = []
    init(_ server: String, _ connections: [Connection]) { serverID = server; self.connections = connections }
    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
    func watchSessionDeletions(known: @escaping @Sendable () async -> [String],
                               deleted: @escaping @Sendable ([String]) async -> Void) async throws {
        guard !connections.isEmpty else { throw SessionDeletionsNotServed() }
        let known = await known()
        asked.append(known.sorted())
        switch connections.removeFirst() {
        case .proves(let ids): await deleted(ids.filter(known.contains))
        case .fails: throw ClientError.http(503)
        }
        throw ClientError.disconnected
    }
}

@MainActor
struct SessionDeletionNoticeTests {
    let studio = SavedServer(name: "studio", kind: .url, address: "https://studio.example.ts.net")
    let vps = SavedServer(name: "vps", kind: .url, address: "https://vps.example.ts.net")

    private func store(_ network: FakeSessionsNetwork, defaults: UserDefaults = UserDefaults(suiteName: UUID().uuidString)!) -> SessionsStore {
        SessionsStore(network: network, seen: SeenSessions(defaults: defaults), drafts: SessionDrafts(defaults: defaults))
    }

    @Test func lettingGoRemovesOnlyThatServersSession() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session(docs, at: 100), SessionTesting.session(api, at: 200)])
        network.set(vps, sessions: [SessionTesting.session(docs, at: 300)])
        let store = store(network)
        await store.refresh([studio, vps])
        let deleted = SessionIdentity(server: "studio", session: docs)
        let elsewhere = SessionIdentity(server: "vps", session: docs)
        store.drafts.save("unsent", for: deleted)
        store.drafts.save("other server", for: elsewhere)

        store.letGo(deleted)
        let revision = store.deletionRevision
        store.letGo(deleted)
        #expect(store.deletionRevision == revision)
        #expect(store.rows.map(\.id) == [elsewhere, SessionIdentity(server: "studio", session: api)])
        #expect(store.drafts.text(for: deleted) == "")
        #expect(store.drafts.text(for: elsewhere) == "other server")
        #expect(store.wasDeleted(deleted) && !store.wasDeleted(elsewhere))
    }

    /// A list that was in flight when a session was deleted, and a screen
    /// that closes afterwards, don't bring it back.
    @Test func lateWritesDoNotBringADeletedSessionBack() async {
        let network = FakeSessionsNetwork()
        let deleted = SessionIdentity(server: "studio", session: docs)
        network.set(studio, sessions: [SessionTesting.session(docs, at: 100), SessionTesting.session(api, at: 100)])
        let store = store(network)
        await store.refresh([studio])
        network.hold(studio)
        let older = Task { await store.retry("studio") }
        await network.waitForHeld()
        store.letGo(deleted)
        network.release(studio)
        await older.value
        store.markSeen(deleted, changed: Date(), working: true)
        store.drafts.save("closing composer", for: deleted)
        #expect(store.rows.map(\.session.id) == [api])
        #expect(store.knownSessions(on: "studio") == [api])
        #expect(store.drafts.text(for: deleted) == "")
    }

    /// Regression: a screen, composer, or dictation that took a claim before
    /// its session was deleted writes nothing for it, even after more
    /// deletions than are remembered.
    @Test func claimsHeldAcrossADeletionOutlastTheFence() async {
        let network = FakeSessionsNetwork()
        let deleted = SessionIdentity(server: "studio", session: docs)
        network.set(studio, sessions: [SessionTesting.session(docs, at: 100), SessionTesting.session(api, at: 100)])
        let store = store(network)
        await store.refresh([studio])
        let screen = store.claim(deleted)
        store.letGo(deleted)
        for n in 0...DeletionFence.capacity { store.letGo(SessionIdentity(server: "studio", session: "gone\(n)")) }
        #expect(!store.wasDeleted(deleted))

        store.markSeen(screen, changed: Date(), working: true)
        store.drafts.save(KeptDraft(text: "closing composer"), for: screen)
        store.drafts.append("dictated", for: screen)
        #expect(store.drafts.text(for: deleted) == "")
        #expect(store.knownSessions(on: "studio") == [api])
    }

    /// Regression: a server's name pointed at another home forgets the old
    /// home's deletions, so the new home's session of the same ID shows and
    /// keeps its draft and marks.
    @Test func aServerPointedElsewhereForgetsTheOldHomesDeletions() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session(docs, at: 100)])
        let store = store(network)
        await store.refresh([studio])
        let id = SessionIdentity(server: "studio", session: docs)
        store.letGo(id)
        #expect(store.rows.isEmpty)

        let moved = SavedServer(name: "studio", kind: .url, address: "https://other.example.ts.net")
        network.set(moved, sessions: [SessionTesting.session(docs, at: 200)])
        await store.refresh([moved])
        #expect(store.rows.map(\.id) == [id])
        #expect(!store.wasDeleted(id))
        store.drafts.save("new home", for: id)
        store.markSeen(store.claim(id), changed: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(store.drafts.text(for: id) == "new home")
        #expect(store.knownSessions(on: "studio") == [docs])
    }

    /// A list that leaves a session out, as one does an archived session,
    /// keeps what this iPhone holds for it.
    @Test func aSessionMissingFromAListKeepsItsDraftAndMarks() async {
        let network = FakeSessionsNetwork()
        let archived = SessionIdentity(server: "studio", session: docs)
        network.set(studio, sessions: [SessionTesting.session(docs, at: 100)])
        let store = store(network)
        await store.refresh([studio])
        store.drafts.save("half a thought", for: archived)
        network.set(studio, sessions: [])
        await store.refresh([studio])
        #expect(store.rows.isEmpty)
        #expect(store.drafts.text(for: archived) == "half a thought")
        #expect(store.knownSessions(on: "studio").contains(docs))
    }

    /// After a relaunch, the sessions with drafts or marks are asked about,
    /// and only those the server proves deleted are let go.
    @Test func aWatchLetsGoOfProvenDeletionsKeptAcrossALaunch() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session(docs, at: 100), SessionTesting.session(api, at: 100)])
        let first = store(network, defaults: defaults)
        await first.refresh([studio])
        first.drafts.save("draft", for: SessionIdentity(server: "studio", session: notes))
        first.drafts.write()

        let deletions = ScriptedDeletions("studio", [.fails, .proves([docs, notes])])
        network.watchDeletions(on: studio, with: deletions)
        let reopened = store(network, defaults: defaults)
        await reopened.refresh([studio])
        await reopened.watchDeletions([studio], retry: .milliseconds(1))
        // The failed lookup proved nothing; the next one let go of two.
        #expect(await deletions.asked.count == 2)
        #expect(await deletions.asked.first == [api, docs, notes].sorted())
        #expect(reopened.rows.map(\.session.id) == [api])
        #expect(reopened.drafts.text(for: SessionIdentity(server: "studio", session: notes)) == "")
        #expect(SessionDrafts(defaults: defaults).text(for: SessionIdentity(server: "studio", session: notes)) == "")
    }

    /// A notice for a server since pointed at another address is ignored.
    @Test func aNoticeForAServerSincePointedElsewhereIsIgnored() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session(docs, at: 100)])
        let store = store(network)
        await store.refresh([studio])
        let moved = SavedServer(name: "studio", kind: .url, address: "https://other.example.ts.net")
        network.set(moved, sessions: [SessionTesting.session(docs, at: 100)])
        await store.refresh([moved])
        store.sessionsDeleted([docs], on: studio)
        #expect(store.rows.map(\.session.id) == [docs])
        #expect(!store.wasDeleted(SessionIdentity(server: "studio", session: docs)))
    }
}
