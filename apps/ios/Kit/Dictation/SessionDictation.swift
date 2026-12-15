import KitClient
import KitDictation
import Observation

/// The composer's dictation for each open session, kept outside its screen
/// so a recording keeps going while the session's changes, files,
/// scratchpad, or a linked session are open over it. One session records at
/// a time. A recording ends when its session is closed, when the Sessions
/// tab is left, or when the app goes to the background, and its words go to
/// the session's draft; nothing is sent without the user.
@MainActor @Observable
final class SessionDictation {
    private let engine: any DictationEngine
    private var dictations: [SessionIdentity: Dictation] = [:]
    /// The sessions open in the Sessions tab, so words for one that was
    /// closed wait for it to open again.
    private var open: Set<SessionIdentity> = []
    /// Composers on screen, counted, since a linked session can be pushed
    /// over another of the same session.
    private var showing: [SessionIdentity: Int] = [:]
    /// Each open session's composer, to put words in its draft or send them.
    @ObservationIgnored private var composers: [SessionIdentity: WeakComposer] = [:]
    /// Closes what each open session's screen shows over its composer.
    @ObservationIgnored private var closers: [SessionIdentity: () -> Void] = [:]
    /// Each session's kept draft, where words for a closed session go.
    @ObservationIgnored private let drafts: SessionDrafts
    /// Asks the screens to go back to a session's composer; the number
    /// changes with each ask.
    private(set) var returning: (session: SessionIdentity, count: Int)?

    @ObservationIgnored private let keepRunning: SharedMicrophone.KeepRunning

    init(engine: any DictationEngine = DictationSupport.engine, drafts: SessionDrafts,
         keepRunning: @escaping SharedMicrophone.KeepRunning = BackgroundTime.keep) {
        self.engine = engine
        self.drafts = drafts
        self.keepRunning = keepRunning
    }

    /// The session's composer dictation, once its screen has appeared.
    func dictation(for id: SessionIdentity) -> Dictation? {
        dictations[id]
    }

    /// The session recording or transcribing, if one is.
    var active: SessionIdentity? {
        dictations.first { $0.value.isActive }?.key
    }

    /// Whether the session's mic can start: no other session records.
    func canStart(_ id: SessionIdentity) -> Bool {
        active.map { $0 == id } ?? true
    }

    /// The recording to show a pill for: one whose composer isn't on screen.
    var away: (session: SessionIdentity, dictation: Dictation)? {
        guard let id = active, showing[id, default: 0] == 0, let dictation = dictations[id] else { return nil }
        return (id, dictation)
    }

    // MARK: Screens

    /// A session's screen appeared with its composer, and how to close what
    /// it shows over the composer. The composer starts with the session's
    /// kept draft, and keeps it as it changes.
    func attach(_ composer: SessionComposer, for id: SessionIdentity, closeOver: @escaping () -> Void) {
        composers[id] = WeakComposer(composer: composer)
        closers[id] = closeOver
        if dictations[id] == nil { dictations[id] = Dictation(engine: engine) }
        if composer.draftChanged == nil {
            // A composer that starts with words, such as a failed fork's message, keeps them.
            // The composer's saves end with its session, however late they come.
            let drafts = drafts, claim = drafts.claim(id)
            if composer.kept.isEmpty { composer.restore(kept: drafts.draft(for: id)) } else { drafts.save(composer.kept, for: claim) }
            composer.draftChanged = { drafts.save($0, for: claim) }
        }
    }

    func composerAppeared(_ id: SessionIdentity) {
        showing[id, default: 0] += 1
    }

    func composerDisappeared(_ id: SessionIdentity) {
        guard let count = showing[id] else { return }
        showing[id] = count > 1 ? count - 1 : nil
    }

    /// The sessions open in the Sessions tab changed. A recording whose
    /// session closed ends, and its words wait in its draft; one still
    /// getting ready is dropped, since nothing was said yet. One that's
    /// transcribing delivers its words when they come.
    func opened(_ sessions: Set<SessionIdentity>) {
        open = sessions
        for (id, dictation) in dictations where !sessions.contains(id) {
            switch dictation.phase {
            case .recording: stop()
            case .preparing: dictation.cancel()
            case .transcribing: break
            case .idle: dictations[id] = nil
            }
        }
        composers = composers.filter { sessions.contains($0.key) && $0.value.composer != nil }
        closers = closers.filter { sessions.contains($0.key) }
    }

    /// A session was deleted: its dictation is thrown away, since its words
    /// have no draft to go to.
    func sessionDeleted(_ id: SessionIdentity) {
        dictations.removeValue(forKey: id)?.cancel()
        composers[id] = nil
        closers[id] = nil
    }

    /// The Sessions tab was left or the app went to the background: a
    /// recording ends and its words go to the draft. One still getting ready
    /// is dropped; one that's transcribing carries on.
    func interrupted() {
        guard let id = active, let dictation = dictations[id] else { return }
        switch dictation.phase {
        case .recording: stop()
        case .preparing: dictation.cancel()
        case .idle, .transcribing: break
        }
    }

    /// Saves each open composer's draft as it is now, as before the app
    /// goes to the background: an upload that just finished or an
    /// attachment just removed may not have been kept yet.
    func keepDrafts() {
        for (id, weak) in composers {
            guard let composer = weak.composer, let save = composer.draftChanged else { continue }
            save(composer.kept)
        }
    }

    /// Adds what was shared from other apps to each session's draft: to the
    /// composer if the session is open, or else to its kept draft. A shell
    /// command becomes a message first, so what's shared doesn't run. A share
    /// is noted as received with the drafts before its file goes, so one
    /// whose file couldn't go isn't added again.
    func receiveShares(from inbox: ShareInbox) {
        let waiting = inbox.waiting()
        guard !waiting.isEmpty else { return }
        for item in waiting where !drafts.receivedShares.contains(item.id.uuidString) {
            let id = SessionIdentity(server: item.server, session: item.session)
            if let composer = composers[id]?.composer, composer.draftChanged != nil {
                composer.receive(sharedText: item.text, attachmentIDs: item.attachmentIDs)
            } else {
                let kept = drafts.draft(for: id)
                drafts.save(KeptDraft(text: SharedItem.join(SessionComposer.messageText(kept.text), item.text),
                                      attachmentIDs: ComposerAttachments.uniqueIDs(kept.attachmentIDs + item.attachmentIDs)), for: id)
            }
            drafts.received(share: item.id)
        }
        drafts.write()
        let left = Set(waiting.filter { !inbox.remove($0.id) }.map(\.id.uuidString))
        drafts.keepReceived(left)
        drafts.write()
    }

    // MARK: The pill

    /// Ends the recording and puts its words in the session's draft.
    func stop() {
        finish { words, claim, composer in
            if let composer { self.add(words, to: composer) } else { self.wait(words, for: claim) }
        }
    }

    /// Ends the recording and sends its words, as ↑ in the composer does.
    func send() {
        finish { words, claim, composer in
            if let composer {
                // The mic is only there while the draft has no words.
                if composer.canDictate { composer.sendDictation(words) } else { self.add(words, to: composer) }
            } else {
                self.wait(words, for: claim)
            }
        }
    }

    /// Throws the recording away.
    func cancel() {
        guard let id = active else { return }
        dictations[id]?.cancel()
    }

    /// Shows the session's composer: its screen closes what's over it, and
    /// the Sessions tab goes back to it.
    func returnToComposer() {
        guard let id = active else { return }
        closers[id]?()
        returning = (id, (returning?.count ?? 0) + 1)
    }

    private func finish(_ deliver: @escaping @MainActor (String, SessionClaim, SessionComposer?) -> Void) {
        guard let id = active, let dictation = dictations[id] else { return }
        if dictation.isPreparing {
            dictation.cancel()
            return
        }
        // Words that come after the session is deleted go nowhere.
        let claim = drafts.claim(id)
        // The app keeps running until the words are in the draft, and the
        // draft is written, even if the app was left meanwhile. If that time
        // runs out first, the words so far go in the draft, never sent, before it ends.
        let delivered = Delivered()
        let end = keepRunning { [self] in
            let soFar = dictation.transcribedSoFar().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !delivered.done, !soFar.isEmpty else { return }
            delivered.done = true
            if open.contains(id), let composer = composers[id]?.composer { add(soFar, to: composer) } else { wait(soFar, for: claim) }
            drafts.write()
        }
        Task {
            defer {
                if !open.contains(id), !dictation.isActive { dictations[id] = nil }
                drafts.write()
                end()
            }
            guard let words = await dictation.finish(), !delivered.done else { return }
            delivered.done = true
            let composer = open.contains(id) ? composers[id]?.composer : nil
            deliver(words, claim, composer)
        }
    }

    private func add(_ words: String, to composer: SessionComposer) {
        composer.place(composer.draft.isEmpty ? words : DictationText.join(composer.draft, words))
    }

    private func wait(_ words: String, for claim: SessionClaim) {
        drafts.append(words, for: claim)
    }

    /// Whether a recording's words went somewhere already.
    private final class Delivered {
        var done = false
    }

    private struct WeakComposer {
        weak var composer: SessionComposer?
    }
}
