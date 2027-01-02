import Foundation
import Observation

/// How a diff lays out its two sides.
public enum DiffLayout: String, CaseIterable, Sendable { case unified = "Unified", split = "Side by side" }

/// A session's diff: the targets it can compare, the observed change list,
/// and each file's pages, read and polled through a `DiffClient`.
@MainActor @Observable public final class DiffState {
    /// How often a shown Diff pane checks the target for changes, as in the TUI.
    public static let pollInterval: Duration = .seconds(5)
    /// Below this width two columns don't fit, so side by side shows unified.
    public static let splitMinimumWidth: CGFloat = 640
    /// Background prefetch stops once this many files are loaded...
    public var prefetchFileLimit = 50
    /// ...or this many diff rows; past it, files load as they come near.
    public var prefetchRowLimit = 5000
    /// How many files past one that comes into view load with it.
    public static let lookahead = 3
    /// The height of one unwrapped row, as last laid out by an editor.
    public static var rowHeight: CGFloat = 17

    /// An unwrapped editor's height for `rows` rows: the rows, the empty line
    /// after the final newline, and the editor's bottom inset.
    public static func estimatedHeight(rows: Int) -> CGFloat {
        ceil(CGFloat(rows + 1) * rowHeight) + 8
    }

    /// The app's diff presentation, which this diff follows.
    public let preferences: DiffPreferences
    public var layout: DiffLayout {
        get { preferences.layout }
        set { preferences.layout = newValue }
    }
    public var wrapLines: Bool {
        get { preferences.wrapLines }
        set { preferences.wrapLines = newValue }
    }
    /// Files whose sections are folded to their header.
    public var collapsed: Set<String> = []
    public var fileStates: [String: DiffState] = [:]
    /// A file's laid-out height by presentation, kept here because the lazy
    /// stack discards its views' state when they scroll away.
    public var measuredHeights: [String: CGFloat] = [:]
    private var fileReadTail: Task<Void, Never>?
    public var catalog: WireDiffTargetCatalog?
    public var target: WireDiffTargetEntry?
    /// The target being switched to. The shown diff stays until its files
    /// arrive, so a switch never blanks the pane.
    public private(set) var pendingTarget: WireDiffTargetEntry?
    /// The working tree, kept ready while another target is shown so
    /// switching back to it shows it at once, and when it was last observed.
    public private(set) var warm: DiffState?
    /// When the shown observation arrived from the server.
    public private(set) var observedAt: ContinuousClock.Instant?
    /// The clock observations are aged by.
    @ObservationIgnored public var now: () -> ContinuousClock.Instant = { .now }
    /// How old a kept working tree's observation may be and still be shown
    /// on a switch; polling keeps it within one interval while another
    /// target is shown.
    public var warmLimit: Duration = DiffState.pollInterval * 2
    public var observation: WireDiffObservation?
    public var files: [WireDiffFileSummary] = []
    public var selectedPath: String?
    public var document: DiffDocument?
    public var loading = false
    public var error: String?
    /// A line under `error` when the reason needs one.
    public var errorDetail: String?
    public var notice: String?
    public var stale = false
    public var fileCursor: String?
    public var lineCursor: String?
    public var navigation: FileAnnotation?
    public var navigationToken = UUID()
    private var hunks: [WireDiffHunk] = []
    private var epoch = UUID()
    private var fileCursors = Set<String>()
    private var lineCursors = Set<String>()
    private var annotationID: UInt64?

    public init(preferences: DiffPreferences = .shared) { self.preferences = preferences }

    /// Files keep independent pagination and native editor identity within one observed revision.
    public func loadFile(_ file: WireDiffFileSummary, client: any DiffClient, session: String) async {
        guard let observation else { return }
        // A first read under way may yet be cancelled, as when its view goes
        // away, which drops the file: wait behind it, and load it then.
        if let reader = fileStates[file.path], reader.document != nil || !reader.loading { return }
        let previous = fileReadTail
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.observation?.revision == observation.revision,
                  self.observation?.target.id == observation.target.id, self.fileStates[file.path] == nil else { return }
            let reader = DiffState(preferences: preferences)
            reader.catalog = self.catalog; reader.target = self.target; reader.observation = observation
            reader.annotationID = self.annotationID
            if let document = self.document, document.file.path == file.path {
                reader.document = document; reader.selectedPath = file.path
                reader.hunks = self.hunks; reader.lineCursor = self.lineCursor
                reader.lineCursors = self.lineCursors; reader.notice = self.notice
                reader.stale = self.stale
                self.fileStates[file.path] = reader
            } else {
                self.fileStates[file.path] = reader
                await reader.read(file, client: client, session: session)
                if Task.isCancelled, self.fileStates[file.path] === reader, reader.document == nil {
                    self.fileStates.removeValue(forKey: file.path)
                }
            }
        }
        fileReadTail = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Loads listed files' first pages in order, one at a time, until the
    /// prefetch budget is spent. A file that comes into view waits behind at
    /// most the one read in flight.
    public func prefetch(client: any DiffClient, session: String) async {
        for file in files where file.contentState == "text" && !collapsed.contains(file.path) {
            guard !Task.isCancelled, pendingTarget == nil, prefetchBudgetRemains else { return }
            await loadFile(file, client: client, session: session)
        }
    }

    /// A file came into view: load it, then the next few.
    public func appeared(_ file: WireDiffFileSummary, client: any DiffClient, session: String) async {
        await loadFile(file, client: client, session: session)
        guard let index = files.firstIndex(where: { $0.path == file.path }) else { return }
        for next in files[(index + 1)...].filter({ $0.contentState == "text" }).prefix(Self.lookahead) {
            guard !Task.isCancelled else { return }
            await loadFile(next, client: client, session: session)
        }
    }

    public var prefetchBudgetRemains: Bool {
        fileStates.count < prefetchFileLimit
            && fileStates.values.reduce(0) { $0 + ($1.document?.rows.count ?? 0) } < prefetchRowLimit
    }

    /// Line totals across the listed files, or nil when the server sent no
    /// counts for any of them.
    public var additions: Int? {
        files.contains { $0.additions != nil } ? files.reduce(0) { $0 + ($1.additions ?? 0) } : nil
    }
    public var deletions: Int? {
        files.contains { $0.deletions != nil } ? files.reduce(0) { $0 + ($1.deletions ?? 0) } : nil
    }

    /// Whether side by side fits a pane `width` points wide.
    public static func splitFits(_ width: CGFloat) -> Bool { width >= splitMinimumWidth }

    /// Lists targets again for the picker without changing what is shown.
    public func refreshCatalog(client: any DiffClient, session: String) async {
        guard let catalog = try? await client.diffTargets(session), !Task.isCancelled else { return }
        self.catalog = catalog
    }

    public func reveal(_ note: FileAnnotation) { navigation = note; navigationToken = UUID() }
    public func invalidate() { fileStates = [:]; epoch = UUID(); catalog = nil; target = nil; pendingTarget = nil; warm = nil; observedAt = nil; observation = nil; files = []; selectedPath = nil; document = nil; loading = false; error = nil; errorDetail = nil }

    /// Fetch in isolation so polling never clears the visible diff or interrupts a draft.
    /// While a branch or commit is shown, `keepingWorkingTreeReady` also
    /// observes the working tree, so a switch back shows it at once; pass it
    /// only while the diff is on screen.
    public func poll(client: any DiffClient, session: String, keepingWorkingTreeReady: Bool = false,
                     canApply: () -> Bool) async {
        guard !loading, canApply() else { return }
        let token = epoch
        // A note opened a target the catalog didn't list: keep its diff until
        // the catalog lists that target, rather than fall back to the first.
        var desired = target
        if target == nil, let captured = observation?.target.id {
            guard let fresh = try? await client.diffTargets(session),
                  epoch == token, !Task.isCancelled, canApply() else { return }
            catalog = fresh
            // Naming it changes nothing shown; the next poll observes it if it can change.
            if let listed = fresh.targets?.first(where: { $0.targetId == captured }) { target = listed }
            return
        }
        if let shown = target, shown.kind != "working_tree" {
            // A branch or commit compares pinned commits, so its diff can't
            // change: list targets only to follow the branch to a new commit,
            // and keep what's shown when nothing continues it.
            guard let fresh = try? await client.diffTargets(session),
                  epoch == token, !Task.isCancelled, canApply() else { return }
            catalog = fresh
            guard let next = Self.successor(of: shown, in: fresh.targets ?? []) else {
                if keepingWorkingTreeReady { await rewarm(fresh, client: client, session: session, token: token) }
                return
            }
            if next.targetId == shown.targetId, observation != nil, error == nil {
                if keepingWorkingTreeReady { await rewarm(fresh, client: client, session: session, token: token) }
                return
            }
            // A moved branch is followed first; the working tree waits a poll.
            desired = next
        }
        // The shown target changes only with the swap below, which a poll
        // keyed by the target can't interrupt half-way.
        let updated = DiffState(preferences: preferences)
        updated.now = now
        updated.target = desired
        updated.selectedPath = selectedPath
        await updated.refresh(client: client, session: session)
        guard epoch == token, !Task.isCancelled, canApply() else { return }
        if let error = updated.error { self.error = error; errorDetail = updated.errorDetail; stale = true; return }
        catalog = updated.catalog
        error = nil; errorDetail = nil
        stale = false
        // Preserve expanded pages, source selection, and scroll position when unchanged.
        if document != nil, target?.targetId == updated.target?.targetId, document?.file.path == updated.document?.file.path,
           document?.file.fileRevision == updated.document?.file.fileRevision,
           observation?.revision == updated.observation?.revision,
           observation?.target.id == updated.observation?.target.id {
            // Still current as of this poll's observation.
            observedAt = updated.observedAt
            return
        }
        epoch = UUID()
        let previous = fileStates
        fileStates = [:]
        target = updated.target; observation = updated.observation; observedAt = updated.observedAt; files = updated.files
        // Files the change didn't touch keep their content, editor, and height.
        if let observation = updated.observation {
            for file in files {
                guard let reader = previous[file.path], let document = reader.document,
                      reader.lineCursor == nil, !reader.loading, reader.error == nil,
                      file.fileRevision != nil, document.file.fileRevision == file.fileRevision,
                      document.observation.target.id == observation.target.id else { continue }
                reader.observation = observation; reader.target = target; reader.catalog = catalog
                reader.document = DiffDocument(observation: observation, file: file, hunks: reader.hunks)
                fileStates[file.path] = reader
            }
        }
        selectedPath = updated.selectedPath; document = updated.document; notice = updated.notice
        fileCursor = updated.fileCursor; lineCursor = updated.lineCursor; hunks = updated.hunks
        fileCursors = updated.fileCursors; lineCursors = updated.lineCursors; annotationID = nil
    }

    public func refresh(client: any DiffClient, session: String) async {
        let token = UUID(); epoch = token; loading = true; error = nil; errorDetail = nil
        defer { if epoch == token { loading = false } }
        do {
            let catalog = try await client.diffTargets(session)
            guard epoch == token, !Task.isCancelled else { return }
            self.catalog = catalog
            // A shown target nothing continues stays shown, rather than give
            // way to the first; an empty pane takes the first.
            let next = target.flatMap { Self.successor(of: $0, in: catalog.targets ?? []) }
            if next == nil, target != nil, observation != nil { return }
            guard let choice = next ?? catalog.targets?.first else {
                fileStates = [:]; target = nil; observation = nil; document = nil; files = []; notice = "No diff targets available."; return
            }
            await select(choice, client: client, session: session)
        } catch { if epoch == token { fail(error) } }
    }

    /// Shows `target`, or its next page of files when `more`. The shown
    /// diff stays, as `pendingTarget` names the new one, until the new one's
    /// first files arrive or it fails; `clearingFolds` then unfolds them.
    public func select(_ target: WireDiffTargetEntry, client: any DiffClient, session: String, more: Bool = false,
                       clearingFolds: Bool = false, readingFirstFile: Bool = true) async {
        guard let catalog else { return }
        if !more, adoptWarm(target, clearingFolds: clearingFolds) { return }
        let token = UUID(); epoch = token; loading = true; error = nil; errorDetail = nil; stale = false
        let priorPath = selectedPath
        if !more { pendingTarget = target }
        defer { if epoch == token { loading = false; pendingTarget = nil } }
        do {
            let page = try await client.observeDiff(session, input: .init(workspaceId: catalog.workspaceId,
                targetReference: target.reference, expectedTargetId: target.targetId,
                expectedTargetRevision: more ? observation?.revision : nil, pageSize: 100, cursor: more ? fileCursor : nil))
            guard epoch == token, !Task.isCancelled else { return }
            if !more { show(target, clearingFolds: clearingFolds) }
            let incoming = page.files ?? []
            guard files.count + incoming.count <= 4000, Set(files.map(\.path)).isDisjoint(with: incoming.map(\.path)) else { throw ClientError.invalidPayload }
            if let cursor = page.nextCursor, !cursor.isEmpty {
                guard !incoming.isEmpty, fileCursors.insert(cursor).inserted else { throw ClientError.invalidPayload }
            }
            observation = page.observation; files += incoming; fileCursor = page.nextCursor?.isEmpty == false ? page.nextCursor : nil
            if !more { observedAt = now() }
            if !page.observation.complete { notice = "The server returned a partial change list (\(page.observation.truncation?.reason ?? "limit reached"))." }
            else if !(page.observation.omissions ?? []).isEmpty { notice = "Some repository entries were omitted by the server." }
            if !more, readingFirstFile, let file = files.first(where: { $0.path == priorPath }) ?? files.first {
                await read(file, client: client, session: session)
            }
        } catch {
            guard epoch == token, !Task.isCancelled else { return }
            if !more { show(target, clearingFolds: clearingFolds) }
            fail(error)
        }
    }

    /// Replaces the shown diff with an empty one of `target`, keeping a
    /// shown working tree ready to come back to.
    private func show(_ target: WireDiffTargetEntry, clearingFolds: Bool) {
        if self.target?.kind == "working_tree", target.kind != "working_tree", observation != nil, error == nil,
           annotationID == nil {
            warm = snapshot()
        }
        fileStates = [:]; pendingTarget = nil
        self.target = target; observation = nil; files = []; document = nil; selectedPath = nil
        fileCursor = nil; lineCursor = nil; hunks = []; fileCursors = []; annotationID = nil; notice = nil
        if clearingFolds { collapsed = [] }
    }

    /// A copy of the shown diff with the files it finished loading. A file
    /// still loading, failed, or opened for a note is left out, so it loads
    /// afresh when shown again.
    private func snapshot() -> DiffState {
        let copy = DiffState(preferences: preferences)
        copy.catalog = catalog; copy.target = target; copy.observation = observation; copy.observedAt = observedAt
        copy.files = files; copy.fileCursor = fileCursor; copy.fileCursors = fileCursors
        copy.fileStates = fileStates.filter { _, reader in
            reader.document != nil && !reader.loading && reader.error == nil && reader.annotationID == nil
        }
        return copy
    }

    /// Shows the kept working tree for `target` when it is recent enough.
    /// Shows the kept working tree for `target` when its observation is
    /// recent enough. Its files show from their own loaded state.
    private func adoptWarm(_ target: WireDiffTargetEntry, clearingFolds: Bool) -> Bool {
        guard target.kind == "working_tree", let warm, let observedAt = warm.observedAt,
              warm.target?.targetId == target.targetId, warm.observation != nil, warm.error == nil,
              now() - observedAt <= warmLimit else { return false }
        epoch = UUID(); loading = false; error = nil; errorDetail = nil; stale = false; pendingTarget = nil
        self.target = target; observation = warm.observation; self.observedAt = observedAt; files = warm.files
        selectedPath = nil; document = nil; notice = nil; hunks = []; lineCursor = nil; lineCursors = []
        fileStates = warm.fileStates; fileCursor = warm.fileCursor; fileCursors = warm.fileCursors; annotationID = nil
        if clearingFolds { collapsed = [] }
        self.warm = nil
        return true
    }

    /// Observes the working tree again while another target is shown,
    /// keeping its loaded files when it hasn't changed.
    private func rewarm(_ catalog: WireDiffTargetCatalog, client: any DiffClient, session: String, token: UUID) async {
        guard let tree = catalog.targets?.first(where: { $0.kind == "working_tree" }) else { warm = nil; return }
        let next = DiffState(preferences: preferences)
        next.catalog = catalog; next.now = now
        // Only the file list: its files load when the working tree is shown.
        await next.select(tree, client: client, session: session, readingFirstFile: false)
        guard epoch == token, !Task.isCancelled, next.observation != nil, next.error == nil else { return }
        if let warm, warm.target?.targetId == tree.targetId, warm.observation?.revision == next.observation?.revision {
            warm.catalog = catalog; warm.observedAt = next.observedAt
        } else {
            warm = next
        }
    }

    /// The target in `targets` that continues `target`: the same one, else,
    /// as a commit moves them, the working tree or the same branch against
    /// the same base.
    public static func successor(of target: WireDiffTargetEntry, in targets: [WireDiffTargetEntry]) -> WireDiffTargetEntry? {
        if let same = targets.first(where: { $0.targetId == target.targetId }) { return same }
        switch target.kind {
        case "working_tree": return targets.first { $0.kind == "working_tree" }
        case "branch":
            return targets.first { $0.kind == "branch" && $0.metadata.refName == target.metadata.refName
                && $0.metadata.baseRefName == target.metadata.baseRefName }
        default: return nil
        }
    }

    public func read(_ file: WireDiffFileSummary, client: any DiffClient, session: String, more: Bool = false) async {
        guard let observation else { return }
        let token = UUID(); epoch = token; loading = true; error = nil; errorDetail = nil; stale = false
        if !more { selectedPath = file.path; document = nil; notice = nil; hunks = []; lineCursor = nil; lineCursors = [] }
        defer { if epoch == token { loading = false } }
        do {
            let page = try await client.readDiff(session, input: .init(targetId: observation.target.id, targetRevision: observation.revision,
                path: file.path, expectedFileRevision: file.fileRevision, annotationId: annotationID,
                pageSize: 500, maxHunks: 10, cursor: more ? lineCursor : nil))
            guard epoch == token, !Task.isCancelled else { return }
            try accept(page, more: more)
        } catch { if epoch == token { fail(error) } }
    }

    public func openAnnotation(_ note: FileAnnotation, client: any DiffClient, session: String) async -> Bool {
        guard let anchor = note.diffAnchor else { return false }
        let token = UUID(); epoch = token; loading = true; error = nil; errorDetail = nil; stale = false; pendingTarget = nil
        defer { if epoch == token { loading = false } }
        do {
            let page = try await client.readDiff(session, input: .init(targetId: anchor.targetId, targetRevision: anchor.targetRevision,
                path: anchor.path, expectedFileRevision: anchor.fileRevision, annotationId: note.id, pageSize: 1000, maxHunks: 20, cursor: nil))
            guard epoch == token, !Task.isCancelled else { return false }
            // A note can open before the pane lists targets, or on one listed since.
            if catalog?.targets?.contains(where: { $0.targetId == anchor.targetId }) != true,
               let fresh = try? await client.diffTargets(session) {
                guard epoch == token, !Task.isCancelled else { return false }
                catalog = fresh
            }
            let sameObservation = observation?.target.id == page.observation.target.id && observation?.revision == page.observation.revision
            if !sameObservation { fileStates = [:]; files = [page.file]; fileCursor = nil }
            else if !files.contains(where: { $0.path == page.file.path }) { files.append(page.file) }
            target = catalog?.targets?.first { $0.targetId == anchor.targetId }
            observation = page.observation; observedAt = now(); selectedPath = page.file.path
            hunks = []; lineCursors = []; annotationID = note.id
            try accept(page, more: false)
            // Walk bounded continuation pages to find the exact anchor, never its mutable file.
            for _ in 0..<100 where document?.range(note.anchor) == nil && lineCursor != nil {
                let next = try await client.readDiff(session, input: .init(targetId: anchor.targetId, targetRevision: anchor.targetRevision,
                    path: anchor.path, expectedFileRevision: anchor.fileRevision, annotationId: note.id, pageSize: 1000, maxHunks: 20, cursor: lineCursor))
                guard epoch == token, !Task.isCancelled else { return false }
                try accept(next, more: true)
            }
            let reader = DiffState(preferences: preferences)
            reader.catalog = catalog; reader.target = target; reader.observation = observation
            reader.document = document; reader.selectedPath = selectedPath; reader.hunks = hunks
            reader.lineCursor = lineCursor; reader.lineCursors = lineCursors
            reader.annotationID = note.id; reader.notice = notice
            fileStates[page.file.path] = reader
            return document?.range(note.anchor) != nil
        } catch { if epoch == token { fail(error) }; return false }
    }

    private func accept(_ page: WireFileDiffPage, more: Bool) throws {
        let incoming = page.hunks ?? []
        if let cursor = page.nextCursor, !cursor.isEmpty {
            guard !incoming.isEmpty, lineCursors.insert(cursor).inserted else { throw ClientError.invalidPayload }
        }
        let combined = (more ? hunks : []) + incoming
        guard combined.reduce(0, { $0 + ($1.lines?.count ?? 0) }) <= 100_000,
              combined.reduce(0, { $0 + ($1.lines ?? []).reduce(0, { $0 + $1.content.utf8.count }) }) <= 8 * 1024 * 1024 else { throw ClientError.oversized }
        hunks = combined
        document = DiffDocument(observation: page.observation, file: page.file, hunks: hunks)
        lineCursor = page.nextCursor?.isEmpty == false ? page.nextCursor : nil
        if page.computation.state == "too_complex" { notice = "This diff is too complex to display within the server limits." }
        else if page.file.contentState != "text" { notice = "\(page.file.contentState.replacingOccurrences(of: "_", with: " ").capitalized) · \(page.file.reason ?? "No text diff available")" }
        else if hunks.isEmpty { notice = page.file.change == "mode_changed" ? "File mode changed; contents are unchanged." : "No textual changes." }
    }
    private func fail(_ error: Error) {
        if error is CancellationError { return }
        self.error = error.localizedDescription
        errorDetail = (error as? DiffReadError)?.detail
        stale = true
    }
}
