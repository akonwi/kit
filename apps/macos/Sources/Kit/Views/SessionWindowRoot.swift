import AppKit
import KitConversationUI
import SwiftUI

/// One window: its session tabs, the selected session's bar, and that
/// session's content. Each tab is bound to one server, through the
/// connection every window shares.
struct SessionWindowRoot: View {
    @Binding var request: SessionWindowRequest
    let windows: SessionWindowRegistry
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("themeConfiguration") private var themeConfiguration = ""
    @AppStorage(SessionTabPlacement.storageKey) private var placement = SessionTabPlacement.side
    @Environment(\.installedThemes) private var installedThemes
    @Environment(\.openWindow) private var openWindow
    @State private var signIn: ProviderSignIn?
    /// Whether first run is showing. It stays until Continue, so signing in
    /// to another provider from the connected step keeps the window on it.
    @State private var firstRun = false

    var body: some View {
        let _ = LaunchMetrics.mark(.windowContent)
        let model = windows.model(for: request)
        // First run signs in this Mac's server; other servers sign in from their launchers.
        let launcher = model.servers.local
        let scheme = SystemAppearance.shared.resolve(appearance)
        let theme = ThemeConfiguration.decode(themeConfiguration).resolved(dark: scheme == .dark, installed: installedThemes)
        let tab = model.selectedTab
        Group {
            if firstRun, let signIn {
                FirstRunView(signIn: signIn) { firstRun = false }
            } else {
                workspace(model: model, tab: tab, theme: theme)
            }
        }
        .disabled(model.creatingIn != nil)
        .accessibilityHidden(model.creatingIn != nil)
        .overlay { newSessionForm(model: model, theme: theme) }
        .modifier(ReleaseNotesPresenter(theme: theme))
        .modifier(SetUpKitPresenter(model: .shared, theme: theme, windowSettled: !firstRun && !tab.opening))
        .modifier(catalogActions(model: model))
        // Any deletion this app makes closes the session's tabs.
        .onReceive(NotificationCenter.default.publisher(for: .kitSessionDeleted)) { notification in
            if let identity = notification.object as? SessionIdentity { model.sessionDeleted(identity, from: placement) }
        }
        .environment(\.mica, theme)
        .foregroundStyle(theme.text)
        .background(WindowBackdrop(color: theme.frame))
        .tint(theme.accent)
        .preferredColorScheme(theme.dark ? .dark : .light)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 820, minHeight: 540)
        .environment(\.sessionNavigation, SessionNavigation(
            openSession: { identity in windows.open(identity, from: model) },
            sessionTitle: { identity in model.tab(for: identity)?.title ?? model.catalogEntry(identity)?.title },
            openLauncher: { model.openLauncher() }))
        .environment(\.serverDirectory, model.servers)
        .transcriptWidthPreference()
        .focusedSceneValue(\.sessionWindow, model)
        .navigationTitle(tab.title)
        .background {
            SessionWindowAttachment(registry: windows, model: model).frame(width: 0, height: 0)
        }
        .task(id: AttachmentKey(model: model)) { model.attachAll() }
        // Settings › Models and Providers start on the server of the tab
        // in the window last used.
        .onChange(of: tab.identity.server, initial: true) { _, server in
            if model.window?.isKeyWindow == true { SettingsRoute.shared.server = server }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if let window = model.window, notification.object as? NSWindow === window {
                SettingsRoute.shared.server = model.selectedTab.identity.server
            }
        }
        .onAppear {
            windows.openWindow = { [openWindow] in openWindow(id: "session", value: $0) }
            windows.restoreRemaining { openWindow(id: "session", value: $0) }
        }
        .task(id: launcher.status.identity?.id) { await checkProviders(launcher, reset: true) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await checkProviders(launcher, reset: false) }
        }
    }

    /// The session tabs, the selected session's bar, and its content.
    @ViewBuilder private func workspace(model: SessionWindowModel, tab: SessionTab, theme: MicaTheme) -> some View {
        switch placement {
        case .side:
            SessionSideLayout(model: model, placement: $placement) {
                SessionBar(tab: tab)
            } tiles: {
                tile(model: model, tab: tab, theme: theme)
            }
        case .top:
            VStack(spacing: 0) {
                SessionTopTabs(model: model, placement: $placement)
                if !tab.isLauncher {
                    SessionBar(tab: tab, showsTitle: false).padding(.horizontal, 6)
                }
                tile(model: model, tab: tab, theme: theme)
            }
        }
    }

    /// Shows first run while the launcher's server has no provider
    /// connected. A server that can't list providers keeps the workspace.
    private func checkProviders(_ server: ServerConnection, reset: Bool) async {
        guard server.status.isConnected else { signIn = nil; firstRun = false; return }
        if reset || signIn == nil { signIn = ProviderSignIn(client: server.client) }
        guard let signIn, signIn.step == .list else { return }
        await signIn.load()
        if signIn.loadError == nil && !signIn.anyConnected { firstRun = true }
    }

    /// The rename or delete sheet a tab's menu asked for, on the session's
    /// own server.
    private func catalogActions(model: SessionWindowModel) -> SessionCatalogActions {
        let connection = model.catalogAction.flatMap { model.servers.connection(named: $0.identity.server) }
        return SessionCatalogActions(
            client: connection?.client,
            refresh: { await connection?.catalog.refresh() },
            target: Binding {
                model.catalogAction.flatMap { model.catalogTarget($0.identity) }
            } set: { session in
                if session == nil { model.catalogAction = nil }
            },
            deleting: Binding { model.catalogAction?.kind == .delete } set: { _ in })
    }

    /// The new session form, over the whole window while a launcher asks for it.
    @ViewBuilder private func newSessionForm(model: SessionWindowModel, theme: MicaTheme) -> some View {
        if let launcher = model.creatingIn, let server = launcher.connection, server.status.isConnected {
            let route = launcher.launcherRoute
            NewSessionOverlay(client: server.client, suggestedModel: server.catalog.sessions.first?.model,
                              place: NewSessionPlace(server),
                              close: {
                                  if model.creatingIn === launcher, launcher.launcherRoute == route { model.creatingIn = nil }
                              }) { session in
                model.showCreated(session, from: launcher, route: route)
            }
            .id(route)
            .environment(\.mica, theme)
        }
    }

    /// The selected tab's content, inset from the window frame. An open
    /// session draws its own tiles; anything else sits in a single tile.
    private func tile(model: SessionWindowModel, tab: SessionTab, theme: MicaTheme) -> some View {
        // A session that has been shown draws its own tiles, whether or not
        // its server can serve it now.
        let tiled = tab.showsSession
        return VStack(spacing: 0) {
            if let error = windows.restoration.error {
                HStack {
                    Text(error).textSelection(.enabled)
                    Button("Retry saving") { windows.restoration.save() }
                }.font(.kit(size: 12)).padding(12)
            }
            SessionTabContent(model: model, tab: tab, placement: placement)
                .id(tab.id)
        }
        .background(tiled ? .clear : theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: tiled ? 0 : 4))
        .overlay { if !tiled { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) } }
        .padding([.trailing, .bottom], tileGap)
        .padding(.leading, placement == .top ? tileGap : 0)
    }
}

/// A tab's content: the launcher, its session, or what its server needs.
struct SessionTabContent: View {
    let model: SessionWindowModel
    let tab: SessionTab
    /// Where the window lists its tabs, which closing this one follows.
    let placement: SessionTabPlacement

    /// What a tab shows.
    enum Shown: Equatable {
        /// The outline, or a launcher's spinner, saying what it waits for.
        case loading(String)
        /// The launcher's sessions.
        case launcher
        /// The session. `serverState` puts its server's state across the
        /// tab, over the session as last known, which stays read-only.
        case session(serverState: Bool)
        /// The server's state, and what to do, in place of the tab's content.
        case serverState
        /// The tab's server isn't saved any more.
        case unknownServer
    }

    @MainActor static func shown(_ tab: SessionTab) -> Shown {
        guard let connection = tab.connection else { return .unknownServer }
        let status = connection.status
        if let label = SessionTabLoading.label(status: status, server: connection.isLocal ? nil : connection.name,
                                               launcher: tab.isLauncher, opening: tab.store?.opening) {
            return .loading(label)
        }
        // A session that has been shown keeps its place whatever its server
        // says, so its tiles, drafts, and scroll positions are there when
        // the server is back.
        if tab.showsSession { return .session(serverState: status.sessionIssue != nil) }
        switch status {
        case .connected, .connecting, .reconnecting: return tab.isLauncher ? .launcher : .session(serverState: false)
        case .unreachable, .incompatible, .signInRequired, .hostKeyChanged, .serverStopped, .needsPairing: return .serverState
        }
    }

    var body: some View {
        if let connection = tab.connection {
            switch Self.shown(tab) {
            case .loading(let label):
                if tab.isLauncher {
                    KitSpinner(label)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .top) { launcherMenu(connection, width: SessionLauncherContent.width) }
                } else {
                    // One outline through connecting and opening, in the
                    // session's place, until the session arrives.
                    SessionSkeleton(label: label)
                        .task(id: connection.status.isConnected) { if tab.store == nil { model.store(for: tab) } }
                }
            case .launcher:
                SessionLauncherView(connection: connection, server: choice(connection), activity: model.activity(on: connection.name),
                                    create: { model.creatingIn = tab }) { session in
                    model.show(SessionIdentity(server: connection.name, session: session.id), in: tab)
                }
            case .session(let serverState):
                if let store = tab.store {
                    VStack(spacing: tileGap) {
                        if serverState { ServerStateBanner(connection: connection, servers: model.servers) }
                        SessionScreen(state: store) { model.storeSelected($0, in: tab) }
                    }
                }
            case .serverState:
                serverState(connection)
            case .unknownServer:
                EmptyView()
            }
        } else {
            UnknownServerView(name: tab.identity.server) { model.requestClose(tab, from: placement) }
        }
    }

    /// What the server needs, in place of a tab with nothing to show.
    @ViewBuilder private func serverState(_ connection: ServerConnection) -> some View {
        if case .needsPairing(let need) = connection.status {
            ServerPairingView(connection: connection, need: need, servers: model.servers, sessionTab: !tab.isLauncher)
                .overlay(alignment: .top) { launcherMenu(connection, width: ServerStateView.width) }
        } else {
            ServerStateView(connection: connection, sessionTab: !tab.isLauncher)
                .overlay(alignment: .top) { launcherMenu(connection, width: ServerStateView.width) }
        }
    }

    private func choice(_ connection: ServerConnection) -> LauncherServerChoice {
        LauncherServerChoice(servers: model.servers, selected: connection.name) { [model, tab] in model.point(tab, at: $0) }
    }

    /// A launcher keeps its server menu above whatever its server shows
    /// while it can't list sessions, so another server can be chosen.
    @ViewBuilder private func launcherMenu(_ connection: ServerConnection, width: CGFloat) -> some View {
        if tab.isLauncher {
            LauncherServerButton(choice: choice(connection))
                .frame(width: width, alignment: .leading)
                .padding(.top, SessionLauncherContent.top - 48)
        }
    }
}

/// What a tab says while its server connects or its session opens.
enum SessionTabLoading {
    /// What the tab waits for: a launcher's spinner says it, and a session
    /// tab's outline reads it to VoiceOver. Nil when the tab has something
    /// else to show. `server` names a server other than this Mac's;
    /// `opening` is the tab's session store's, once it has one.
    static func label(status: ServerStatus, server: String?, launcher: Bool, opening: SessionOpening?) -> String? {
        let name = server ?? "Kit"
        // A session that has opened stays readable while its server is checked.
        let waiting = launcher || opening == nil || opening == .loading
        switch status {
        case .connecting where waiting: return "Connecting to \(name)"
        case .reconnecting where waiting: return "Reconnecting to \(name)"
        case .connected where waiting && !launcher: return "Opening session"
        case .connected, .connecting, .reconnecting: return nil
        case .unreachable, .incompatible, .signInRequired, .hostKeyChanged, .serverStopped, .needsPairing:
            return nil
        }
    }
}

/// Reattaches tabs when the window's tabs or selection change, a server
/// connects, reconnects, or restarts, or background tabs may attach.
private struct AttachmentKey: Equatable {
    let tabs: [UUID]
    let selected: UUID
    /// Whether background tabs attach: the selected tab is settled, or they
    /// have waited long enough.
    let background: Bool
    /// Connected servers, each with its connection, route, and running instance.
    let connected: [String]

    @MainActor init(model: SessionWindowModel) {
        tabs = model.tabs.map(\.id)
        selected = model.selectedTab.id
        background = model.attachesBackgroundTabs || model.selectedTabSettled
        connected = model.servers.connections.compactMap { connection in
            guard connection.status.isConnected, let identity = connection.status.identity else { return nil }
            return "\(connection.name) \(ObjectIdentifier(connection).hashValue) \(connection.route) \(identity.instance)"
        }
    }
}

extension FocusedValues {
    @Entry var sessionWindow: SessionWindowModel?
}
