import Foundation
import Observation

/// Client-owned references only. Conversation content remains exclusively in daemon memory.
@MainActor @Observable
final class TemporarySessions {
    static let shared = TemporarySessions()
    private let defaults: UserDefaults
    private let key = "temporarySessionIdentities"
    private(set) var identities: Set<SessionIdentity>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        identities = defaults.data(forKey: key).flatMap {
            try? JSONDecoder().decode(Set<SessionIdentity>.self, from: $0)
        } ?? []
    }

    func contains(server: String, session: String) -> Bool {
        identities.contains(SessionIdentity(server: server, session: session))
    }

    func remember(server: String, session: String) {
        identities.insert(SessionIdentity(server: server, session: session))
        save()
    }

    func forget(_ identity: SessionIdentity) {
        identities.remove(identity)
        save()
    }

    /// Keeps a server's temporary sessions under the server's new name.
    func serverRenamed(from name: String, to newName: String) {
        guard identities.contains(where: { $0.server == name }) else { return }
        identities = Set(identities.map { $0.server == name ? SessionIdentity(server: newName, session: $0.session) : $0 })
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(identities) { defaults.set(data, forKey: key) }
    }

    func ids(on server: String) -> Set<String> {
        Set(identities.lazy.filter { $0.server == server }.map(\.session))
    }

    func catalog(client: any SessionClient) async throws -> [SessionExcerpt] {
        let listed = try await client.sessions()
        let temps = try await summaries(ids(on: client.serverID), client: client)
        let replaced = Set(temps.map(\.id))
        return listed.filter { !replaced.contains($0.id) } + temps
    }

    func summaries(_ ids: Set<String>, client: any SessionClient) async throws -> [SessionExcerpt] {
        var result: [SessionExcerpt] = []
        for id in ids.sorted() {
            try Task.checkCancellation()
            let identity = SessionIdentity(server: client.serverID, session: id)
            do {
                var session = try await client.snapshot(id)
                try Task.checkCancellation()
                guard identities.contains(identity) else { continue }
                session.isTemporary = true
                // Catalogs carry metadata only, not another copy of the transcript.
                session.messages = []
                result.append(session)
            } catch ClientError.http(404) {
                try Task.checkCancellation()
                forget(identity)
            } catch ClientError.missingSession {
                try Task.checkCancellation()
                forget(identity)
            }
        }
        return result
    }
}
