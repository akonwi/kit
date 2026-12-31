import KitClient
import KitConversationUI
import SwiftUI

/// Sessions waiting for a response first, then families, filtered by server.
struct SessionsView: View {
    @Environment(ServerStore.self) private var servers
    @Environment(SessionsStore.self) private var store
    @Environment(SessionDictation.self) private var dictations
    @Environment(\.scenePhase) private var scenePhase
    @State private var catalogVisible = false
    @State private var filter = SessionsStore.Filter.all
    /// The open session, when one is.
    @State private var path: [SessionIdentity] = []
    @State private var newSession: NewSessionForm?
    /// The session being renamed from its row's menu.
    @State private var renaming: ListedSession?
    /// The session whose deletion is being confirmed. Kept after the alert
    /// closes so its words don't change while it fades.
    @State private var confirming: ListedSession?
    @State private var confirmingDelete = false
    /// The session being deleted, until the list no longer shows it or
    /// until its failure is seen.
    @State private var deleting: ListedSession?

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // A lone All chip filters nothing, so it isn't shown.
                    if filterChoices.count > 1 {
                        filters
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                    }
                    content
                }
                .padding(.bottom, 24)
            }
            .background(Theme.raised)
            .navigationTitle("Sessions")
            .navigationDestination(for: SessionIdentity.self) { id in
                if let server = store.server(named: id.server) {
                    // A session opened in place of another starts afresh.
                    SessionScreen(identity: id, client: store.network.client(for: server))
                        .id(id)
                } else {
                    ContentUnavailableView("Server removed", systemImage: "server.rack",
                                           description: Text("\(id.server) is no longer paired with this iPhone."))
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New session", systemImage: "plus", action: startSession)
                        .disabled(store.servers.isEmpty)
                        .accessibilityIdentifier("new-session")
                }
            }
            .sheet(item: $newSession) { form in
                NewSessionSheet(form: form) { session in
                    path = [session]
                    Task { await store.retry(session.server) }
                }
            }
            .sheet(item: $renaming) { listed in
                RenameSessionSheet(actions: listed.actions) {
                    Task { await store.retry(listed.id.server) }
                }
            }
            .alert(confirming?.confirmation.title ?? "", isPresented: $confirmingDelete, presenting: confirming) { listed in
                Button("Cancel", role: .cancel) {}
                Button(listed.confirmation.button, role: .destructive) { delete(listed) }
            } message: { listed in
                Text(listed.confirmation.message)
            }
            .alert("Couldn’t delete", isPresented: deleteFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deleting?.actions.deleteError ?? "")
            }
            .overlay { if let deleting, deleting.actions.deleteError == nil { DeletingOverlay() } }
            .refreshable { await store.refresh(saved) }
            .onAppear { catalogVisible = true; updateCatalogFeeds() }
            .onChange(of: Watching(servers: saved, active: scenePhase == .active)) { updateCatalogFeeds() }
            .onDisappear { catalogVisible = false; store.stopFeeds() }
            .onChange(of: filterChoices) { _, choices in
                if !choices.contains(filter) { filter = .all }
            }
        }
        // A recording whose composer isn't on screen shows over every screen of the stack.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let away = dictations.away {
                RecordingPill(dictation: away.dictation, title: store.title(of: away.session),
                              stop: dictations.stop, send: dictations.send, cancel: dictations.cancel,
                              open: dictations.returnToComposer)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: dictations.away?.session)
        // Hears deletions while the app is in front (ADR 0089), on the stack
        // so a session open over the list hears its own; coming back asks
        // again about the sessions this iPhone keeps.
        .task(id: Watching(servers: saved, active: scenePhase == .active)) {
            guard scenePhase == .active else { return }
            await store.watchDeletions(saved)
        }
        .onChange(of: store.deletionRevision) { closeDeletedSessions() }
        // On the stack, which stays on screen while sessions are pushed, so a
        // linked session pushed over another is the one on screen.
        .onChange(of: path.last, initial: true) { _, open in store.onScreen = open }
        .onChange(of: path, initial: true) { _, path in dictations.opened(Set(path)) }
        .onChange(of: dictations.returning?.count) {
            guard let id = dictations.returning?.session, let open = path.lastIndex(of: id) else { return }
            path.removeSubrange(path.index(after: open)...)
        }
        // A recording ends in its draft when the app or this tab is left.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .background else { return }
            dictations.interrupted()
            dictations.keepDrafts()
            store.drafts.write()
        }
        .onDisappear { dictations.interrupted() }
        // Set on the stack so pushed sessions see it.
        .environment(\.openSession, OpenSessionAction { path = [$0] } push: { id in
            // A session already open goes back to it rather than open twice.
            if let open = path.lastIndex(of: id) { path.removeSubrange(path.index(after: open)...) }
            else { path.append(id) }
        })
    }

    private var saved: [SavedServer] { servers.entries.map(\.server) }

    private func updateCatalogFeeds() {
        if catalogVisible && scenePhase == .active { store.configureFeeds(saved) }
        else { store.stopFeeds() }
    }

    /// What restarts the deletion watches: a server saved anew, under any
    /// name, kind, or address, or the app coming to the front.
    private struct Watching: Equatable {
        let servers: [SavedServer]
        let active: Bool
    }

    /// Opens the new session form on the server of the latest session.
    private func startSession() {
        let network = store.network, store = store
        let recent = store.recentRows
        let places = NewSessionForm.places(servers: store.servers, rows: recent)
        newSession = NewSessionForm(places: places, server: recent.first?.server) { name in
            guard let server = store.server(named: name) else { return UnpairedServer(name: name) }
            return network.client(for: server)
        }
    }

    // MARK: Filters

    private var filterChoices: [SessionsStore.Filter] { store.filterChoices }

    private var filters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(filterChoices, id: \.self) { choice in
                    FilterChip(title: title(choice), selected: filter == choice) {
                        filter = choice
                    }
                }
            }
            .padding(.horizontal, 20)
        }
        .scrollIndicators(.hidden)
    }

    private func title(_ filter: SessionsStore.Filter) -> String {
        switch filter {
        case .all: "All"
        case .server(let name): name
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        let sections = store.sections(filter)
        let problems = store.problems.filter { filter == .all || filter == .server($0.server) }
        VStack(spacing: 0) {
            ForEach(problems) { problem in
                ServerProblemBanner(problem: problem) {
                    Task { await store.retry(problem.server) }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            if sections.isEmpty {
                if store.loaded {
                    empty
                } else {
                    ProgressView()
                        .padding(.top, 120)
                        .frame(maxWidth: .infinity)
                }
            } else {
                // Keep a session in one ForEach when its request clears.
                // Across two lazy loops SwiftUI can reuse the waiting label
                // for the same identity after it moves into Other sessions.
                let items = sections.waiting.map { SessionsStore.ListItem(row: $0, parentTitle: nil) } + sections.others
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            VStack(alignment: .leading, spacing: 0) {
                                if item.id == sections.waiting.first?.id {
                                    heading("Needs you", top: 3)
                                } else if !sections.waiting.isEmpty, item.id == sections.others.first?.id {
                                    heading("Other sessions", top: 16)
                                }
                                link(item, now: context.date)
                            }
                        }
                    }
                }
                .padding(.top, problems.isEmpty ? 12 : 9)
            }
        }
    }

    private func heading(_ title: String, top: CGFloat) -> some View {
        Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
            .padding(.horizontal, 20).padding(.top, top).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func link(_ item: SessionsStore.ListItem, now: Date) -> some View {
        NavigationLink(value: item.id) {
            SessionRow(row: item.row, now: now, parentTitle: item.parentTitle)
        }
        .buttonStyle(.plain)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contextMenu { menu(item.row) }
    }

    // MARK: Row menu

    /// Rename and Delete, on a long press of a row. Both are off while its server can’t be reached.
    @ViewBuilder
    private func menu(_ row: SessionsStore.Row) -> some View {
        let confirmation = SessionActions.DeleteConfirmation(session: row.session.title,
                                                             temporary: row.session.isTemporary == true)
        Group {
            Button("Rename…", systemImage: "pencil") { renaming = listed(row) }
            DeleteMenuButton(title: confirmation.item) {
                confirming = listed(row)
                confirmingDelete = confirming != nil
            }
        }
        .disabled(row.stale)
    }

    /// What the menu acts through for a row: the session as the list last read it.
    private func listed(_ row: SessionsStore.Row) -> ListedSession? {
        guard let server = store.server(named: row.server) else { return nil }
        let actions = SessionActions(identity: row.id, client: store.network.client(for: server))
        actions.reconcile(row.session)
        return ListedSession(actions: actions)
    }

    /// Deletes the session, keeping the progress up until the list reads its server again.
    private func delete(_ listed: ListedSession) {
        deleting = listed
        Task {
            guard await listed.actions.delete() else { return }
            store.letGo(listed.id)
            await store.retry(listed.id.server)
            deleting = nil
        }
    }

    /// Goes back from deleted sessions to the screen before the first, and
    /// throws away their dictation.
    private func closeDeletedSessions() {
        for id in Set(path) where store.wasDeleted(id) { dictations.sessionDeleted(id) }
        if let first = path.firstIndex(where: store.wasDeleted) { path.removeSubrange(first...) }
    }

    private var deleteFailed: Binding<Bool> {
        Binding(get: { deleting?.actions.deleteError != nil }, set: { if !$0 { deleting = nil } })
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "apple.terminal")
                .font(.system(size: 28))
                .foregroundStyle(Theme.muted)
                .padding(.bottom, 4)
            Text("No sessions yet")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text(emptyDetail)
                .font(.system(size: 15))
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 40)
        .padding(.top, 140)
        .frame(maxWidth: .infinity)
    }

    private var emptyDetail: String {
        switch filter {
        case .server(let name): return "Sessions from \(name) show up here, including ones you start on your Mac."
        case .all:
            let names = store.servers.formatted(.list(type: .and))
            return "Sessions from \(names) show up here, including ones you start on your Mac."
        }
    }
}

/// A listed session acted on from its row's menu.
struct ListedSession: Identifiable {
    let id: SessionIdentity
    let actions: SessionActions
    let confirmation: SessionActions.DeleteConfirmation

    @MainActor init(actions: SessionActions) {
        id = actions.identity
        self.actions = actions
        confirmation = actions.deleteConfirmation
    }
}

/// A filter in the row under the title.
struct FilterChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Theme.surface : Theme.text)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(selected ? Theme.text : Theme.surface, in: Capsule())
                .overlay {
                    if !selected { Capsule().strokeBorder(Theme.border, lineWidth: 0.5) }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A server whose sessions can't be listed now.
struct ServerProblemBanner: View {
    let problem: SessionsStore.Problem
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ServerStateIndicator(state: problem.state)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if case .unreachable = problem.state {
                Button("Retry", action: retry)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel("Retry \(problem.server)")
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .circular))
        .overlay { RoundedRectangle(cornerRadius: Theme.cardRadius, style: .circular).strokeBorder(Theme.border, lineWidth: 0.5) }
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        if case .unreachable = problem.state { return "Can’t reach \(problem.server)" }
        return problem.server
    }

    private var detail: String {
        if case .unreachable = problem.state {
            guard let listedAt = problem.listedAt else { return "Its sessions show once it answers." }
            return "Its sessions show their state from \(listedAt.formatted(date: .omitted, time: .shortened))."
        }
        return ServerStatePresentation.summary(problem.state)
    }
}

/// One session: a lane for what it needs, its title, a preview, and where it runs.
struct SessionRow: View {
    let row: SessionsStore.Row
    let now: Date
    let parentTitle: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            MicaSessionMark(row.mark)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(row.session.title)
                        .font(.system(size: 17, weight: row.stands ? .semibold : .regular))
                        .foregroundStyle(row.stale ? Theme.muted : Theme.text)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let changed = row.changed {
                        Text(SessionFormat.age(changed, now: now))
                            .font(.system(size: 15))
                            .foregroundStyle(Theme.muted)
                    }
                }
                if let preview = row.preview {
                    Text(preview.text(stale: row.stale))
                        .font(.system(size: 15))
                        .foregroundStyle(previewColor(preview))
                        .lineLimit(1)
                }
                Text("\(row.server) · \(SessionFormat.directory(row.session.cwd ?? row.session.workspace))")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            .padding(.bottom, 11)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Theme.border).frame(height: 0.5)
            }
        }
        .padding(.leading, parentTitle == nil ? 20 : 42)
        .padding(.trailing, 20)
        .padding(.top, 11)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private func previewColor(_ preview: SessionPreview) -> Color {
        if case .asking = preview, !row.stale { return Theme.warning }
        return Theme.muted
    }

    private var accessibilityLabel: String {
        var parts = [row.session.title]
        if let status = row.statusDescription { parts.append(status) }
        if let preview = row.preview { parts.append(preview.text(stale: row.stale)) }
        if let parentTitle { parts.append("Child of \(parentTitle)") }
        parts.append(row.server)
        return parts.joined(separator: ", ")
    }
}

extension SessionsStore.Row {
    var statusDescription: String? {
        switch status {
        case .awaitingResponse: return stale ? "Last seen waiting" : "Needs you"
        case .running: return stale ? "Last seen working" : "Working"
        case .idle:
            let change = finishedAt != nil ? "Finished" : unseen ? "Unseen changes" : nil
            return stale ? ["Offline", change].compactMap { $0 }.joined(separator: ", ") : change
        }
    }

    /// Unseen changes affect title weight and sorting, not the mark.
    var mark: MicaSessionMark.Kind {
        if stale { return .stale }
        switch status {
        case .awaitingResponse: return .waiting
        case .running: return .working
        case .idle: return .idle
        }
    }
}

/// Opens a session in place of the one shown, such as a fork just made, or
/// over it, such as one a transcript mentions, so Back returns to it.
struct OpenSessionAction {
    let open: @MainActor (SessionIdentity) -> Void
    var push: @MainActor (SessionIdentity) -> Void = { _ in }
    @MainActor func callAsFunction(_ id: SessionIdentity) { open(id) }
}

extension EnvironmentValues {
    @Entry var openSession = OpenSessionAction { _ in }
}
