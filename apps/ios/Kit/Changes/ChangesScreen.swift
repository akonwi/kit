import KitClient
import SwiftUI

/// A session's changes as one scroll of unified diffs, a section per file,
/// with the composer below so a follow-up can go straight back to the agent.
struct ChangesScreen: View {
    let diff: DiffState
    let client: any DiffClient & AnnotationClient
    let feed: SessionFeed
    let composer: SessionComposer
    let actions: SessionActions
    let interactions: SessionInteractions
    @Environment(\.scenePhase) private var scenePhase
    /// The switch to another target in flight; a newer one cancels it.
    @State private var selecting: Task<Void, Never>?
    /// The comment to scroll to once its card is shown.
    @State private var revealing: UInt64?
    /// A chip's comment whose code changed and whose file left the diff.
    @State private var orphan: FileAnnotation?

    private var session: String { feed.identity.session }
    private var annotations: AnnotationState { composer.annotations }

    /// Whether an anchor's file is in this diff.
    private func shows(_ anchor: WireAnnotationAnchor) -> Bool {
        anchor.workingTreeDiff.map { lines in diff.files.contains { $0.path == lines.path } } ?? false
    }

    private func save(_ editor: AnnotationState.Editor) {
        let document = editor.anchor.workingTreeDiff.flatMap { diff.fileStates[$0.path]?.document }
        Task {
            await annotations.save(client: client, session: session, anchor: DiffComments.current(editor.anchor, in: document),
                                   editing: editor.editing, replacing: editor.replacing)
        }
    }

    /// Keeps the end of the lines being commented on above the composer.
    private func showSelection(_ proxy: ScrollViewProxy) {
        guard annotations.editor != nil else { return }
        withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(DiffComments.selectionID) }
    }

    var body: some View {
        content
            .background(Theme.surface)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .toolbar {
                ToolbarItem(placement: .principal) { header }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .topBarTrailing) { targetPill }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) { viewMenu }
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                if let editor = annotations.editor {
                    LineCommentComposer(annotations: annotations, editor: editor, shown: shows(editor.anchor)) { save(editor) }
                } else if !feed.unavailable {
                    ComposerBar(composer: composer, actions: actions, interactions: interactions, feed: feed,
                                revealComment: { diff.reveal($0) }) { feed.reconnect() }
                }
            }
            .alert("The code under this comment changed", isPresented: Binding(
                get: { orphan != nil }, set: { if !$0 { orphan = nil } }), presenting: orphan) { note in
                Button("Delete", role: .destructive) { composer.removeComment(note) }
                Button("Cancel", role: .cancel) {}
            } message: { note in
                Text("\(note.label) isn’t in these changes any more. Delete the comment to send without it.")
            }
            // Whether comments' code changed is known when they're read.
            .task(id: diff.observation?.revision ?? "") {
                try? await composer.annotations.refresh(client: client, session: session)
            }
            .onDisappear { selecting?.cancel(); selecting = nil }
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                await feed.view()
            }
            .task {
                if diff.catalog == nil && diff.document == nil { await diff.refresh(client: client, session: session) }
            }
            // Fetch files ahead of the reader so they arrive at their size.
            .task(id: "\(diff.observation?.target.id ?? "")|\(diff.observation?.revision ?? "")|\(diff.files.count)") {
                await diff.prefetch(client: client, session: session)
            }
            // Check the target for changes while shown, as the Mac does.
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: DiffState.pollInterval) } catch { return }
                    await diff.poll(client: client, session: session) { true }
                }
            }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Changes")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text(feed.session?.title ?? "")
                .font(.system(size: 12))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
        }
        .frame(minWidth: 0, idealWidth: 10_000, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// The pill names what's compared and opens a menu of Uncommitted and
    /// Branch. A switch names its target at once, before its diff arrives.
    private var targetPill: some View {
        let targets = diff.catalog?.targets ?? []
        let workingTree = ChangesFormat.workingTree(in: targets)
        let branch = ChangesFormat.branch(in: targets)
        let shown = diff.pendingTarget ?? diff.target
        let current = ChangesFormat.selection(shown, observed: diff.pendingTarget != nil || diff.observation != nil, branch: branch)
        let name = ChangesFormat.pill(shown, selection: current)
        return Menu {
            Toggle(isOn: Binding(get: { current == .uncommitted }, set: { on in
                if on, let workingTree { choose(workingTree) }
            })) {
                Text("Uncommitted")
                if let detail = ChangesFormat.uncommittedDetail(diff, selection: current) { Text(detail) }
            }
            .disabled(workingTree == nil)
            Toggle(isOn: Binding(get: { current == .branch }, set: { on in
                if on, let branch { choose(branch) }
            })) {
                Text("Branch")
                Text(ChangesFormat.branchDetail(branch))
            }
            .disabled(branch == nil)
        } label: {
            HStack(spacing: 4) {
                Text(name)
                    .font(.system(size: 15, weight: .semibold, design: current == .other && shown?.kind == "commit" ? .monospaced : .default))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .bold))
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 6)
        }
        .accessibilityLabel("Compare: \(name)")
        .accessibilityIdentifier("changes-target")
    }

    private func choose(_ target: WireDiffTargetEntry) {
        selecting?.cancel()
        selecting = Task { await diff.select(target, client: client, session: session) }
    }

    private var viewMenu: some View {
        Menu {
            Toggle("Wrap lines", systemImage: "text.word.spacing", isOn: Binding(
                get: { diff.wrapLines }, set: { diff.wrapLines = $0 }))
            Button("Refresh", systemImage: "arrow.clockwise") {
                Task { await diff.refresh(client: client, session: session) }
            }
            .disabled(diff.loading)
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(Theme.text)
                .accessibilityLabel("Changes options")
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if diff.files.isEmpty {
            emptyState
        } else {
            // The shown diff stays, dimmed and still, until a switch's files arrive.
            document
                .opacity(diff.pendingTarget == nil ? 1 : 0.5)
                .allowsHitTesting(diff.pendingTarget == nil)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if let error = diff.error {
            ContentUnavailableView {
                Label(error, systemImage: "exclamationmark.triangle")
            } description: {
                if let detail = diff.errorDetail { Text(detail) }
            } actions: {
                Button("Try Again") { Task { await diff.refresh(client: client, session: session) } }
            }
        } else if diff.loading || diff.catalog == nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(ChangesFormat.empty(diff), systemImage: "checkmark.circle")
        }
    }

    private var document: some View {
        ScrollViewReader { proxy in
            scroll
                // The keyboard and a growing comment take room at the bottom.
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentInsets.bottom } action: { _, _ in showSelection(proxy) }
                .onChange(of: annotations.editor?.token) { showSelection(proxy) }
                // A chip's comment: its target, then its file, then its card.
                .task(id: "\(diff.navigationToken)|\(diff.observation?.target.id ?? "")|\(diff.files.count)") {
                    await reveal(proxy)
                }
                .environment(\.commentReveal, CommentReveal(id: revealing) { id in
                    revealing = nil
                    Task { withAnimation { proxy.scrollTo(DiffComments.cardID(id), anchor: .center) } }
                })
        }
    }

    /// Brings a chip's comment into view: switches to the comparison it was
    /// written on, unfolds its file, and scrolls there. The card scrolls
    /// itself into the middle once it's shown.
    private func reveal(_ proxy: ScrollViewProxy) async {
        guard let note = diff.navigation, let anchor = note.diffAnchor else { return }
        if diff.observation?.target.id != anchor.targetId {
            guard !diff.loading else { return }
            if diff.catalog?.targets?.contains(where: { $0.targetId == anchor.targetId }) != true {
                await diff.refreshCatalog(client: client, session: session)
            }
            guard let target = diff.catalog?.targets?.first(where: { $0.targetId == anchor.targetId }) else {
                diff.navigation = nil
                return
            }
            await diff.select(target, client: client, session: session)
            return
        }
        guard diff.files.contains(where: { $0.path == anchor.path }) else {
            // Every file is here and its file isn't: it can only be deleted.
            if diff.fileCursor == nil, !diff.loading, diff.observation != nil {
                diff.navigation = nil
                if note.stale { orphan = note }
            }
            return
        }
        diff.navigation = nil
        diff.collapsed.remove(anchor.path)
        proxy.scrollTo(anchor.path, anchor: .top)
        revealing = note.id
    }

    private var scroll: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                summary
                if let notice = diff.notice { DiffNote(text: notice) }
                if let error = diff.error { DiffNote(text: error, warning: true) }
                ForEach(diff.files, id: \.path) { file in
                    let collapsed = diff.collapsed.contains(file.path)
                    Section {
                        if !collapsed {
                            DiffFileBody(file: file, diff: diff, annotations: composer.annotations,
                                         client: client, session: session)
                        }
                    } header: {
                        DiffFileHeader(file: file, collapsed: collapsed) {
                            if collapsed { diff.collapsed.remove(file.path) } else { diff.collapsed.insert(file.path) }
                        }
                    }
                }
                if diff.fileCursor != nil {
                    DiffNote(text: "Loading more files…", loading: true)
                        .task(id: "\(diff.fileCursor ?? "")\(diff.loading)") {
                            guard !diff.loading, let target = diff.target else { return }
                            await diff.select(target, client: client, session: session, more: true)
                        }
                }
            }
            .padding(.bottom, 16)
        }
    }

    /// `4 files changed +48 −12` above the first file.
    private var summary: some View {
        HStack(spacing: 6) {
            Text("\(ChangesFormat.files(diff.files.count, more: diff.fileCursor != nil)) changed")
                .foregroundStyle(Theme.muted)
            if let additions = diff.additions { Text("+\(additions)").foregroundStyle(Theme.success) }
            if let deletions = diff.deletions { Text("−\(deletions)").foregroundStyle(Theme.danger) }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("changes-summary")
    }
}

/// A quiet line in the diff: why a file has no text, or what is loading.
struct DiffNote: View {
    let text: String
    var loading = false
    var warning = false

    var body: some View {
        HStack(spacing: 8) {
            if loading { ProgressView().controlSize(.small) }
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(warning ? Theme.warning : Theme.muted)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
