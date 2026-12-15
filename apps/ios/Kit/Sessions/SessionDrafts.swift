import Foundation
import KitClient
import KitDictation

/// A session's kept draft: its words, and the attachments already uploaded
/// for it, by their IDs on the server.
struct KeptDraft: Equatable, Sendable {
    var text = ""
    var attachmentIDs: [String] = []

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachmentIDs.isEmpty }
}

/// A hold on a session's draft and seen marks by something that may write
/// them after a deletion it hasn't heard of, as a closing screen, its
/// composer, or a finishing dictation does. Deleting the session releases
/// every claim on it, so what took one never writes for it again, however
/// many deletions follow (ADR 0089).
@MainActor
final class SessionClaim {
    let id: SessionIdentity
    fileprivate(set) var released: Bool

    fileprivate init(id: SessionIdentity, released: Bool) {
        self.id = id
        self.released = released
    }
}

/// What's typed, dictated, or attached in each session's composer, kept on
/// this iPhone so a draft is there when the session opens again, as on the
/// Mac. Words and uploaded attachments are kept; comments and uploads still
/// on their way stay with the screen. A draft is kept until its session is
/// proven deleted (ADR 0089) or its server is removed; a list that leaves the
/// session out, as one does for an archived session, doesn't end it.
@MainActor
final class SessionDrafts {
    private let defaults: UserDefaults
    private static let key = "sessions.drafts"
    private static let receivedKey = "sessions.receivedShares"
    /// Each session's draft, by `server␟session`.
    private var drafts: [String: KeptDraft]
    /// Each server's recently deleted sessions, so a draft saved late
    /// without a claim, as a share's is, doesn't bring theirs back.
    private var deleted: [String: DeletionFence] = [:]
    /// The claims on each session, by `server␟session`, released when it's
    /// deleted or its server removed.
    private var claims: [String: [WeakClaim]] = [:]
    private var writeScheduled = false
    /// Shares from other apps already in their drafts, by ID, written with
    /// the drafts so a share isn't added twice when its file outlives them.
    private(set) var receivedShares: Set<String>

    /// How long typing settles before drafts are written.
    static let writeDelay: Duration = .milliseconds(500)

    init(defaults: UserDefaults = SharedStorage.defaults) {
        self.defaults = defaults
        drafts = Self.read(defaults.dictionary(forKey: Self.key) ?? [:])
        receivedShares = Set(defaults.stringArray(forKey: Self.receivedKey) ?? [])
    }

    /// Drafts as written: a dictionary of text and attachment IDs, or just
    /// the text, as drafts were first kept.
    private static func read(_ stored: [String: Any]) -> [String: KeptDraft] {
        stored.compactMapValues { value in
            if let text = value as? String { return KeptDraft(text: text) }
            guard let fields = value as? [String: Any] else { return nil }
            return KeptDraft(text: fields["text"] as? String ?? "", attachmentIDs: fields["attachments"] as? [String] ?? [])
        }
    }

    private var stored: [String: Any] {
        drafts.mapValues { ["text": $0.text, "attachments": $0.attachmentIDs] as [String: Any] }
    }

    private static func key(_ id: SessionIdentity) -> String { id.server + "\u{1F}" + id.session }

    func draft(for id: SessionIdentity) -> KeptDraft {
        drafts[Self.key(id)] ?? KeptDraft()
    }

    func text(for id: SessionIdentity) -> String {
        draft(for: id).text
    }

    /// Keeps the session's draft; an empty one is forgotten. Writing waits
    /// for typing to settle.
    func save(_ draft: KeptDraft, for id: SessionIdentity) {
        let key = Self.key(id)
        let kept = draft.isEmpty ? nil : draft
        guard drafts[key] != kept, deleted[id.server]?.contains(id.session) != true else { return }
        drafts[key] = kept
        scheduleWrite()
    }

    /// Keeps the claimed session's draft, unless the session was deleted
    /// since the claim was taken.
    func save(_ draft: KeptDraft, for claim: SessionClaim) {
        guard !claim.released else { return }
        save(draft, for: claim.id)
    }

    /// Adds words after the claimed session's draft, unless the session was
    /// deleted since the claim was taken.
    func append(_ words: String, for claim: SessionClaim) {
        guard !claim.released else { return }
        append(words, for: claim.id)
    }

    /// A claim on the session's draft and marks, already released if the
    /// session is known to be deleted.
    func claim(_ id: SessionIdentity) -> SessionClaim {
        let key = Self.key(id)
        let claim = SessionClaim(id: id, released: deleted[id.server]?.contains(id.session) == true)
        guard !claim.released else { return claim }
        claims[key] = (claims[key] ?? []).filter { $0.claim != nil } + [WeakClaim(claim: claim)]
        return claim
    }

    private func release(_ key: String) {
        for held in claims.removeValue(forKey: key) ?? [] { held.claim?.released = true }
    }

    /// Keeps the session's draft words, with its attachments.
    func save(_ text: String, for id: SessionIdentity) {
        var kept = draft(for: id)
        kept.text = text
        save(kept, for: id)
    }

    /// Adds words after the session's draft.
    func append(_ words: String, for id: SessionIdentity) {
        let text = text(for: id)
        save(text.isEmpty ? words : DictationText.join(text, words), for: id)
    }

    /// Notes that a share is in its draft. It's written with the drafts.
    func received(share id: UUID) {
        receivedShares.insert(id.uuidString)
    }

    /// Forgets shares that no longer wait, keeping the ones still waiting.
    func keepReceived(_ waiting: Set<String>) {
        receivedShares.formIntersection(waiting)
    }

    /// The sessions of a server that have drafts, which the server is asked
    /// about when it may have deleted them.
    func sessions(on server: String) -> [String] {
        let prefix = server + "\u{1F}"
        return drafts.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.sorted()
    }

    /// Forgets a deleted session's draft, and any saved for it later.
    func forget(_ id: SessionIdentity) {
        let key = Self.key(id)
        deleted[id.server, default: DeletionFence()].record(id.session)
        release(key)
        guard drafts.removeValue(forKey: key) != nil else { return }
        write()
    }

    /// The server's name was pointed at another home: deletions heard from
    /// the old one no longer hold back drafts.
    func repointed(_ server: String) {
        deleted[server] = nil
    }

    /// Forgets a removed server's drafts.
    func forget(_ server: String) {
        deleted[server] = nil
        let prefix = server + "\u{1F}"
        for key in claims.keys where key.hasPrefix(prefix) { release(key) }
        let kept = drafts.filter { !$0.key.hasPrefix(prefix) }
        guard kept.count != drafts.count else { return }
        drafts = kept
        write()
    }

    #if DEBUG
    /// Forgets every draft, for UI tests.
    func forgetAll() {
        drafts = [:]
        write()
    }
    #endif

    /// Writes the drafts now, as when the app is left.
    func write() {
        writeScheduled = false
        if drafts.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(stored, forKey: Self.key) }
        if receivedShares.isEmpty { defaults.removeObject(forKey: Self.receivedKey) }
        else { defaults.set(receivedShares.sorted(), forKey: Self.receivedKey) }
    }

    private struct WeakClaim {
        weak var claim: SessionClaim?
    }

    private func scheduleWrite() {
        guard !writeScheduled else { return }
        writeScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.writeDelay)
            guard let self, self.writeScheduled else { return }
            self.write()
        }
    }
}
