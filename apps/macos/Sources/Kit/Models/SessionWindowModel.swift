import AppKit
import Foundation
import Observation

/// Where a window lists its session tabs.
enum SessionTabPlacement: String {
    case side, top
    static let storageKey = "sessionTabPlacement"
}

/// One session tab. A tab without a session shows the launcher. Its store,
/// and therefore its stream, drafts, and workspace, lives as long as the tab,
/// so switching tabs keeps every session's state.
@MainActor @Observable
final class SessionTab: Identifiable {
    let id = UUID()
    fileprivate(set) var identity: SessionIdentity
    fileprivate(set) var store: SessionStore?
    /// A restored tile layout, applied when the tab's store is created.
    fileprivate var savedArrangement: TileArrangement?
    /// The title the tab last showed, until its server describes the session.
    fileprivate var savedTitle: String?
    /// The route of its server the tab's store attached by.
    fileprivate var attachedRoute = 0
    /// The app's servers, whose catalogs describe tabs not yet opened.
    private weak var servers: ServerDirectory?

    init(identity: SessionIdentity, servers: ServerDirectory? = nil) {
        self.identity = identity
        self.servers = servers
    }

    var isLauncher: Bool { identity.session.isEmpty }
    /// Whether the tab is still opening its session, as a tab restored at
    /// launch does, on a server that can serve it.
    var opening: Bool {
        guard !isLauncher, serverIssue == nil else { return false }
        guard let store else { return true }
        return store.opening == .loading
    }
    /// The connection to the server the tab is bound to, while that server is known.
    var connection: ServerConnection? { servers?.connection(named: identity.server) }
    /// The server's name when it isn't this app's own, to label the tab.
    var serverLabel: String? { isLauncher ? nil : identity.serverLabel }
    /// What the tab's server needs from the user while it can't serve the tab.
    var serverIssue: String? {
        guard !isLauncher, servers != nil else { return nil }
        guard let connection else { return "Server isn’t saved" }
        return connection.status.sessionIssue
    }
    /// Whether the tab's server missed a check and is being tried again.
    var reconnecting: Bool {
        if case .reconnecting = connection?.status { true } else { false }
    }
    /// Whether the tab draws its session's tiles: the session has been shown
    /// and its server is known. A server that can't serve it keeps them on
    /// screen, read-only, with the server's state above them.
    var showsSession: Bool {
        !isLauncher && connection != nil && store?.opening == .open
    }
    /// The live session once opened; until then, its catalog entry.
    var session: SessionExcerpt? {
        store?.selected ?? connection?.catalog.sessions.first { $0.id == identity.session }
    }
    var title: String { session?.title ?? savedTitle ?? (isLauncher ? "New session" : identity.session) }
    var status: SessionTabStatus { store?.tabStatus ?? .idle }
    /// A turn finished while the user was elsewhere; cleared when the tab is
    /// next shown in a focused window.
    fileprivate(set) var finished = false
    /// The last status the window recorded, to detect a finished turn.
    fileprivate var recordedStatus: SessionTabStatus = .idle
    /// Whether the tab's marker calls for attention; idle tabs recede.
    var needsAttention: Bool { status != .idle || finished || serverIssue != nil }
    var statusLabel: String? { serverIssue ?? status.label ?? (finished ? "Finished" : nil) }
    /// The session's working directory, which names its project on a top tab.
    var directory: String { session?.cwd ?? session?.workspace ?? "" }
    /// The session whose model created this one, until its server describes it.
    fileprivate var createdBy: String?
    /// The session this one came from, as a fork or an agent's work.
    var parentSessionID: String? { isLauncher ? nil : session?.parentSessionID ?? createdBy }
}

extension ServerStatus {
    /// What a server needs from the user while it can't serve its sessions.
    var sessionIssue: String? {
        switch self {
        case .unreachable: "Can’t connect"
        case .incompatible(let mismatch): mismatch.serverIsOlder ? "Server needs a newer Kit" : "Needs a newer Kit for Mac"
        case .needsPairing: "Pair again"
        case .signInRequired: "Sign in"
        case .hostKeyChanged: "Host key changed"
        case .serverStopped: "Server stopped"
        case .connecting, .connected, .reconnecting: nil
        }
    }
}

/// A row of the sidebar's session tree.
typealias SessionTreeRow = SessionTree<SessionTab>.Row

/// A window's session tabs. Each tab is bound to one server; the app's
/// servers are shared by every window.
@MainActor @Observable
final class SessionWindowModel: Identifiable {
    let id: UUID
    let servers: ServerDirectory
    private(set) var tabs: [SessionTab]
    private(set) var selectedTabID: UUID {
        // Choosing a tab closes a peeking sidebar.
        didSet { if selectedTabID != oldValue { sidebarPeek.close() } }
    }
    /// Sessions whose children the sidebar hides.
    private(set) var collapsed: Set<String>
    /// The sidebar's width, with In Sidebar placement. Kept apart from
    /// `sidebarHidden` so views that only show or hide don't follow a drag.
    private(set) var sidebarWidth: CGFloat
    /// Whether the sidebar is hidden, with In Sidebar placement.
    private(set) var sidebarHidden: Bool
    /// The sidebar's width and whether it is hidden.
    var sidebar: SessionSidebarLayout { SessionSidebarLayout(width: sidebarWidth, hidden: sidebarHidden) }
    /// The hidden sidebar, shown over the tiles while its toggle is hovered.
    let sidebarPeek: SessionSidebarPeek
    private(set) var sidebarOrder: [String]
    /// Counts the times hiding the sidebar asked for keyboard focus to move
    /// to the selected tile, so a row that held it doesn't strand it.
    private(set) var sidebarFocusHandoffs = 0
    /// Called after the sidebar's layout is set, to remember it for new windows.
    @ObservationIgnored var onSidebarChange: (SessionSidebarLayout) -> Void = { _ in }
    /// The launcher tab whose new session form is open over the window.
    var creatingIn: SessionTab?
    /// The rename or delete a tab's menu asked for, while its sheet is open.
    var catalogAction: SessionCatalogAction?
    /// Tabs whose deleted session already asked them to close.
    @ObservationIgnored private var closingDeleted: Set<UUID> = []
    @ObservationIgnored weak var window: NSWindow?
    /// Keeps the window's traffic lights in the chrome row while it is open.
    @ObservationIgnored var trafficLights: TrafficLightPlacement?
    /// Called after tabs, selection, or tile layouts change, to record
    /// restoration intent.
    @ObservationIgnored var onChange: (SessionWindowModel) -> Void = { _ in }
    /// A pending capture of tile layout changes, which can arrive with every
    /// divider drag step.
    @ObservationIgnored private var layoutCapture: Task<Void, Never>?
    static let layoutCaptureDelay: Duration = .milliseconds(500)
    /// Waits out `layoutCaptureDelay`.
    @ObservationIgnored private let sleeper: Sleeper

    static let defaultServer = ServerClient.localID

    init(id: UUID, servers: ServerDirectory = .inert(), sessions: [SessionIdentity] = [], selected: SessionIdentity? = nil,
         layouts: [SessionIdentity: TileArrangement] = [:], collapsed: Set<String> = [],
         titles: [SessionIdentity: String] = [:], sidebar: SessionSidebarLayout = SessionSidebarLayout(), sidebarOrder: [String] = [],
         sleep: @escaping Sleeper = realTimeSleeper) {
        self.id = id
        self.sleeper = sleep
        self.servers = servers
        self.collapsed = collapsed
        self.sidebarOrder = sidebarOrder
        sidebarWidth = sidebar.width
        sidebarHidden = sidebar.hidden
        sidebarPeek = SessionSidebarPeek(sleep: sleep)
        let tabs = sessions.isEmpty
            ? [SessionTab(identity: Self.launcherIdentity(servers), servers: servers)]
            : sessions.map { identity in
                let tab = SessionTab(identity: identity, servers: servers)
                tab.savedArrangement = layouts[identity]
                tab.savedTitle = titles[identity]
                return tab
            }
        self.tabs = tabs
        selectedTabID = (selected.flatMap { identity in tabs.first { $0.identity == identity } } ?? tabs[0]).id
        tabHints.onHold = { [weak self] held in self?.commandHeld(held) }
    }

    /// A new launcher, on the server last chosen in a launcher.
    static func launcherIdentity(_ servers: ServerDirectory) -> SessionIdentity {
        SessionIdentity(server: servers.launcherDefault, session: "")
    }

    var launcherIdentity: SessionIdentity { Self.launcherIdentity(servers) }

    /// A session's key in the sidebar tree and in collapsed families. Keys
    /// of the local server's sessions are their IDs, as earlier builds
    /// saved; other servers' are prefixed with the server's name, which
    /// session IDs can't contain.
    static func treeKey(_ identity: SessionIdentity) -> String {
        identity.server == defaultServer ? identity.session : identity.server + "/" + identity.session
    }

    /// The session a tree key names.
    static func identity(treeKey key: String) -> SessionIdentity {
        guard let slash = key.firstIndex(of: "/") else { return SessionIdentity(server: defaultServer, session: key) }
        return SessionIdentity(server: String(key[..<slash]), session: String(key[key.index(after: slash)...]))
    }

    /// The catalog entry for a session, from its server's catalog.
    func catalogEntry(_ identity: SessionIdentity) -> SessionExcerpt? {
        servers.connection(named: identity.server)?.catalog.sessions.first { $0.id == identity.session }
    }

    var selectedTab: SessionTab { tabs.first { $0.id == selectedTabID } ?? tabs[0] }
    var selectedIndex: Int { tabs.firstIndex { $0.id == selectedTabID } ?? 0 }

    /// The sidebar's session tree, with collapsed families folded.
    var rows: [SessionTreeRow] { tree(collapsed: collapsed) }
    /// Every tab in family order, as the sidebar lists them unfolded.
    var familyOrder: [SessionTab] { sidebarOpenTabs(collapsed: []) }

    private func sidebarOpenTabs(collapsed: Set<String>) -> [SessionTab] {
        guard !sidebarOrder.isEmpty else {
            let rows = tree(collapsed: collapsed)
            return sidebarGrouped(rows.filter { $0.tab?.isLauncher != true }, id: \.id, collapsed: collapsed)
                .compactMap(\.tab) + rows.compactMap(\.tab).filter(\.isLauncher)
        }
        let entries = sidebarEntries
        let rows = SessionSidebarInventory.rows(entries, order: sidebarKeys(entries), collapsed: collapsed)
        return sidebarGrouped(rows, id: \.id, collapsed: collapsed)
            .compactMap { tab(for: Self.identity(treeKey: $0.id)) } + tabs.filter(\.isLauncher)
    }

    /// Whether the sidebar groups its sessions by server: whenever the app
    /// knows more than one, whether or not they can be reached.
    var groupsByServer: Bool { servers.connections.count > 1 }

    /// The servers the sidebar has a section for, in order, while it groups.
    var sidebarServers: [String] { servers.connections.map(\.name) }

    /// `rows` in the order the sidebar shows them: by server while it
    /// groups, without the rows of folded servers.
    func sidebarGrouped<Row>(_ rows: [Row], id: (Row) -> String, collapsed: Set<String>) -> [Row] {
        guard groupsByServer else { return rows }
        return SessionSidebarInventory.grouped(rows, id: id, servers: sidebarServers, collapsed: collapsed)
    }

    /// Whether the sidebar hides a server's sessions under its header.
    func isServerFolded(_ server: String) -> Bool {
        collapsed.contains(SessionSidebarInventory.serverKey(server))
    }

    /// Folds or unfolds a server's section of the sidebar.
    func toggleServerFolded(_ server: String) {
        toggleCollapsed(SessionSidebarInventory.serverKey(server))
    }

    /// Opens the launcher on `server` with its new session form, as + on
    /// the sidebar's server header does. A server that can't serve one yet
    /// shows what it needs in the launcher instead.
    func newSession(on server: String) {
        guard let connection = servers.connection(named: server) else { return }
        sidebarPeek.close()
        let launcher: SessionTab
        if let existing = tabs.first(where: \.isLauncher) {
            point(existing, at: server)
            select(existing)
            launcher = existing
        } else {
            servers.launcherServer = server
            launcher = open(SessionIdentity(server: server, session: ""))
        }
        if connection.status.isConnected { creatingIn = launcher }
    }

    /// The tabs next/previous follow: the sidebar's visible tab rows, or
    /// every top tab in the order the user arranged them.
    func navigableTabs(_ placement: SessionTabPlacement) -> [SessionTab] {
        placement == .side ? sidebarOpenTabs(collapsed: collapsed) : tabs
    }

    /// What ⌘1–⌘9 reach: the open tabs the sidebar shows, top to bottom,
    /// skipping those in collapsed families, or every top tab, left to
    /// right. Sessions without a tab never get numbers.
    func numberedRows(_ placement: SessionTabPlacement) -> [SessionTreeRow.Content] {
        navigableTabs(placement).map { .tab($0) }
    }

    /// How many rows have a numbered shortcut, ⌘1 to ⌘9.
    static let numberedShortcuts = 9

    /// The number of each row a numbered shortcut reaches.
    func shortcutNumbers(_ placement: SessionTabPlacement) -> TabShortcutNumbers {
        var numbers = TabShortcutNumbers()
        for (index, content) in numberedRows(placement).prefix(Self.numberedShortcuts).enumerated() {
            switch content {
            case .tab(let tab): numbers.tabs[tab.id] = index + 1
            case .closedParent(let key, _): numbers.closedParents[key] = index + 1
            }
        }
        return numbers
    }

    /// Shows each tab's ⌘ number while ⌘ is held in this window.
    let tabHints = TabNumberHints()

    /// Whether a dialog over the window has the keyboard, so holding ⌘
    /// doesn't number the tabs behind it.
    var dialogCoversTabs: Bool {
        creatingIn != nil || selectedTab.store.map { $0.ui.palette || $0.ui.filePicker } == true
    }

    /// The numbers the tabs show now: while ⌘ is held, unless a dialog is up.
    func tabNumberHints(_ placement: SessionTabPlacement) -> TabShortcutNumbers {
        tabHints.shown && !dialogCoversTabs ? shortcutNumbers(placement) : .none
    }

    /// The parent's title for a tab whose session came from another.
    func parentTitle(of tab: SessionTab) -> String? {
        guard let parent = tab.parentSessionID else { return nil }
        let identity = SessionIdentity(server: tab.identity.server, session: parent)
        guard !wasDeleted(identity) else { return nil }
        return self.tab(for: identity)?.title
            ?? catalogEntry(identity)?.title
            ?? tab.session?.parentSessionName
    }

    /// A session's children and forks share its server, so the tree links
    /// each tab only to sessions on its own server.
    private func tree(collapsed: Set<String>) -> [SessionTreeRow] {
        SessionTree.rows(tabs, session: { $0.isLauncher ? nil : Self.treeKey($0.identity) },
                         parent: { tab in
                             tab.parentSessionID.map { Self.treeKey(SessionIdentity(server: tab.identity.server, session: $0)) }
                         },
                         catalog: { key in
                             let identity = Self.identity(treeKey: key)
                             if let session = self.catalogEntry(identity) {
                                 let parent = session.parentSessionID.map { Self.treeKey(SessionIdentity(server: identity.server, session: $0)) }
                                 return .init(title: session.title, parent: parent)
                             }
                             // A deleted parent leaves its children at the top level.
                             if self.wasDeleted(identity) { return nil }
                             // Outside the catalog, a child may still know its parent's name.
                             let name = self.tabs.lazy.compactMap { tab in
                                 tab.identity.server == identity.server && tab.parentSessionID == identity.session
                                     ? tab.session?.parentSessionName : nil
                             }.first
                             return name.map { .init(title: $0, parent: nil) }
                         },
                         collapsed: collapsed)
    }

    /// Whether this app deleted the session. Its children may still name it
    /// until their server describes them again.
    private func wasDeleted(_ identity: SessionIdentity) -> Bool {
        servers.connection(named: identity.server)?.catalog.wasDeleted(identity.session) == true
    }

    // MARK: Rename and delete from a tab

    /// The session a rename or delete acts on: its catalog entry, or what its
    /// tab shows. A temporary session is marked, so it is disposed of.
    func catalogTarget(_ identity: SessionIdentity) -> SessionExcerpt? {
        guard !identity.session.isEmpty, !wasDeleted(identity),
              var session = catalogEntry(identity) ?? tab(for: identity)?.session else { return nil }
        session.messages = []
        if TemporarySessions.shared.contains(server: identity.server, session: identity.session) { session.isTemporary = true }
        return session
    }

    /// Why a session can't be renamed or deleted from its tab, or nil when it can.
    func catalogActionUnavailableReason(_ identity: SessionIdentity) -> String? {
        let connection = servers.connection(named: identity.server)
        return SessionTabMenu.unavailableReason(
            status: connection?.status, demo: connection?.client.isDemo ?? false,
            sessionKnown: catalogTarget(identity) != nil,
            sessionUnavailable: wasDeleted(identity) || tab(for: identity)?.store?.unavailable == true)
    }

    /// A session tab's context menu.
    func menuItems(for tab: SessionTab) -> [SessionTabMenuItem] {
        SessionTabMenu.items(launcher: tab.isLauncher,
                             unavailable: tab.isLauncher ? nil : catalogActionUnavailableReason(tab.identity))
    }

    /// A closed parent's context menu, by its tree key.
    func menuItems(closedParent key: String) -> [SessionTabMenuItem] {
        let identity = Self.identity(treeKey: key)
        return SessionTabMenu.closedParentItems(unavailable: catalogActionUnavailableReason(identity))
    }

    /// Asks to rename or delete a session, which opens its sheet. The
    /// selection doesn't change.
    func requestCatalogAction(_ kind: SessionCatalogAction.Kind, for identity: SessionIdentity) {
        guard catalogActionUnavailableReason(identity) == nil else { return }
        catalogAction = SessionCatalogAction(identity: identity, kind: kind)
    }

    /// Closes a session this app deleted, in whichever window shows it, as
    /// Close Tab from `placement` would, asking first if that would end
    /// commands running in its terminals. A tab kept open shows the session
    /// as unavailable.
    func sessionDeleted(_ identity: SessionIdentity, from placement: SessionTabPlacement) {
        servers.connection(named: identity.server)?.catalog.sessionDeleted(identity)
        if catalogAction?.identity == identity { catalogAction = nil }
        guard let tab = tab(for: identity) else { return }
        tab.store?.sessionDeleted(identity)
        // The app's deletion and the server's notice both arrive; a tab asks
        // to close once, and one kept open stays unavailable.
        guard closingDeleted.insert(tab.id).inserted else { return }
        requestClose(tab, from: placement)
    }

    /// Hides the sidebar, or shows it again.
    func toggleSidebar() {
        setSidebarHidden(!sidebarHidden)
    }

    /// Hides or shows the sidebar. Either closes a peek; hiding hands the
    /// keyboard to the selected tile.
    func setSidebarHidden(_ hidden: Bool) {
        sidebarPeek.close()
        guard hidden != sidebarHidden else { return }
        sidebarHidden = hidden
        if hidden { sidebarFocusHandoffs += 1 }
        commitSidebar()
    }

    /// Follows a drag of the sidebar's edge to `width`, in whole points
    /// within its limits. The width is remembered when the drag ends.
    func dragSidebar(to width: CGFloat) {
        let clamped = SessionSidebarLayout.clamped(width.rounded())
        if clamped != sidebarWidth { sidebarWidth = clamped }
    }

    /// Ends a drag of the sidebar's edge that began at `start`. Letting go
    /// short of `hidingWidth` hides the sidebar at the width it had before.
    func endSidebarDrag(at width: CGFloat, from start: CGFloat) {
        if width < SessionSidebarLayout.hidingWidth {
            sidebarWidth = SessionSidebarLayout.clamped(start.rounded())
            setSidebarHidden(true)
        } else {
            sidebarWidth = SessionSidebarLayout.clamped(width.rounded())
            commitSidebar()
        }
    }

    /// Sets the sidebar's width, within its limits.
    func setSidebarWidth(_ width: CGFloat) {
        sidebarWidth = SessionSidebarLayout.clamped(width)
        commitSidebar()
    }

    /// Holding ⌘ alone peeks the hidden sidebar, so the tab numbers show,
    /// unless a dialog has the keyboard.
    func commandHeld(_ held: Bool) {
        sidebarPeek.command(held: held && sidebarHidden && !dialogCoversTabs)
    }

    /// Whether a tab the user isn't looking at waits for an answer, which
    /// the hidden sidebar's toggle points out.
    var hiddenTabNeedsAnswer: Bool {
        Self.needsAnswer(tabs.map { ($0.id, $0.status) }, selected: selectedTabID)
    }

    /// Whether a tab other than the selected one waits for an answer.
    static func needsAnswer(_ tabs: [(id: UUID, status: SessionTabStatus)], selected: UUID) -> Bool {
        tabs.contains { $0.id != selected && $0.status == .awaitingResponse }
    }

    private func commitSidebar() {
        onSidebarChange(sidebar)
        onChange(self)
    }

    /// Shows or hides a session's children in the sidebar, by its tree key.
    func toggleCollapsed(_ key: String) {
        if collapsed.remove(key) == nil { collapsed.insert(key) }
        onChange(self)
    }

    var sidebarEntries: [SessionExcerpt] { SessionSidebarInventory.entries(servers.connections, tabs: tabs) }

    func sidebarKeys(_ entries: [SessionExcerpt]) -> [String] {
        SessionSidebarInventory.orderedKeys(entries, keeping: sidebarOrder, tabs: tabs)
    }

    func rememberSidebarOrder(_ keys: [String]) {
        guard keys != sidebarOrder else { return }
        sidebarOrder = keys
        onChange(self)
    }

    func moveSidebarFamily(_ id: String, beside target: String, after: Bool) {
        let entries = sidebarEntries
        let keys = sidebarKeys(entries)
        let rows = SessionSidebarInventory.rows(entries, order: keys)
        guard let order = SessionSidebarInventory.Tree.order(moving: id, beside: target, after: after, in: rows)?.map(\.id),
              order != rows.map(\.id) else { return }
        // Keep positions for sessions temporarily missing from the catalog.
        let shown = Set(order)
        var arranged = order.makeIterator()
        sidebarOrder = keys.map { shown.contains($0) ? arranged.next() ?? $0 : $0 }
        let open = Dictionary(uniqueKeysWithValues: tabs.filter { !$0.isLauncher }.map { (Self.treeKey($0.identity), $0) })
        // The strip follows the sidebar, server by server while it groups.
        tabs = sidebarGrouped(order, id: { $0 }, collapsed: []).compactMap { open[$0] } + tabs.filter(\.isLauncher)
        onChange(self)
    }

    /// Moves a family before or after a sibling family.
    func move(_ id: String, beside target: String, after: Bool) {
        guard let order = SessionTree.order(moving: id, beside: target, after: after, in: tree(collapsed: [])),
              order.count == tabs.count, !zip(order, tabs).allSatisfy({ $0 === $1 }) else { return }
        tabs = order
        onChange(self)
    }

    /// Moves one tab to a gap in the tab order, as dragging a top tab does;
    /// its family doesn't follow. Gap `i` is before tab `i`, and the tab
    /// count is after the last. The sidebar's tree follows the new order.
    func move(_ tab: SessionTab, toGap gap: Int) {
        guard let source = tabs.firstIndex(where: { $0 === tab }), (0...tabs.count).contains(gap),
              gap != source, gap != source + 1 else { return }
        tabs.remove(at: source)
        tabs.insert(tab, at: gap > source ? gap - 1 : gap)
        // The sidebar follows. Before it has listed anything, it shows tabs
        // in tab order, so there's no saved order to update.
        if !sidebarOrder.isEmpty {
            let open = tabs.filter { !$0.isLauncher }.map { Self.treeKey($0.identity) }
            sidebarOrder = SessionSidebarInventory.reordering(sidebarOrder, open: open)
        }
        onChange(self)
    }

    /// Moves a tab one place left (-1) or right (1) in the tab order.
    func move(_ tab: SessionTab, by offset: Int) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        // Left lands before the tab to the left; right after the tab to the right.
        move(tab, toGap: offset < 0 ? index - 1 : index + 2)
    }

    /// Expands the families that hide a tab, and the server folded over it,
    /// so a selected tab is visible.
    private func reveal(_ tab: SessionTab) {
        guard !collapsed.isEmpty, !tab.isLauncher else { return }
        collapsed.remove(SessionSidebarInventory.serverKey(tab.identity.server))
        let all = inventoryRows
        let key = Self.treeKey(tab.identity)
        guard var index = all.firstIndex(where: { $0.id == key }) else { return }
        var depth = all[index].depth
        var ancestors: [String] = []
        while index > 0, depth > 0 {
            index -= 1
            if all[index].depth < depth {
                ancestors.append(all[index].id)
                depth = all[index].depth
            }
        }
        collapsed.subtract(ancestors)
    }

    /// Forgets collapsed families that no longer appear, and folded servers
    /// the app no longer knows. A server whose catalog hasn't loaded keeps
    /// its families, which may be listed yet.
    private func pruneCollapsed() {
        guard !collapsed.isEmpty else { return }
        let parents = Set(inventoryRows.filter(\.hasChildren).map(\.id))
        collapsed = collapsed.filter { key in
            if let server = SessionSidebarInventory.server(folded: key) { return servers.connection(named: server) != nil }
            return parents.contains(key) || servers.connection(named: Self.identity(treeKey: key).server)?.catalog.loaded == false
        }
    }

    /// The sidebar's whole inventory, every family unfolded, in its order.
    private var inventoryRows: [SessionSidebarInventory.Tree.Row] {
        let entries = sidebarEntries
        return SessionSidebarInventory.rows(entries, order: sidebarKeys(entries))
    }

    /// Session identities to restore, in tab order; launcher tabs are not intent.
    var sessions: [SessionIdentity] { tabs.filter { !$0.isLauncher }.map(\.identity) }
    /// The status of each of `server`'s session tabs that is working or
    /// awaiting a response, for a launcher listing that server.
    func activity(on server: String) -> [String: SessionTabStatus] {
        var activity: [String: SessionTabStatus] = [:]
        for tab in tabs where !tab.isLauncher && tab.status != .idle && tab.identity.server == server {
            activity[tab.identity.session] = tab.status
        }
        return activity
    }

    var selectedSession: SessionIdentity? { selectedTab.isLauncher ? nil : selectedTab.identity }
    /// Tile layouts to restore, for session tabs whose layout isn't the default.
    var layouts: [SessionIdentity: TileArrangement] {
        var result: [SessionIdentity: TileArrangement] = [:]
        for tab in tabs where !tab.isLauncher {
            if let arrangement = tab.store?.ui.workspace.arrangement ?? tab.savedArrangement, !arrangement.isDefault {
                result[tab.identity] = arrangement
            }
        }
        return result
    }

    /// The titles session tabs show, to name them while their server can't.
    var titles: [SessionIdentity: String] {
        var result: [SessionIdentity: String] = [:]
        for tab in tabs where !tab.isLauncher {
            if let title = tab.session?.title ?? tab.savedTitle { result[tab.identity] = title }
        }
        return result
    }

    var hasPendingLayoutCapture: Bool { layoutCapture != nil }

    /// Records pending layout changes now, as when the app quits.
    func captureLayouts() {
        guard layoutCapture != nil else { return }
        layoutCapture?.cancel()
        layoutCapture = nil
        onChange(self)
    }

    func tab(for identity: SessionIdentity) -> SessionTab? {
        tabs.first { !$0.isLauncher && $0.identity == identity }
    }

    func select(_ tab: SessionTab) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        let folded = collapsed
        reveal(tab)
        guard selectedTabID != tab.id else {
            if collapsed != folded { onChange(self) }
            return
        }
        selectedTabID = tab.id
        if isFocused { tab.finished = false }
        onChange(self)
    }

    /// Whether the window is key, so its selected tab is in front of the user.
    @ObservationIgnored var isFocused = true {
        didSet { if isFocused { selectedTab.finished = false } }
    }

    /// Records a tab's status. A turn that ends while the tab is not in front
    /// of the user marks it finished.
    func record(_ status: SessionTabStatus, for tab: SessionTab) {
        let previous = tab.recordedStatus
        tab.recordedStatus = status
        if status != .idle {
            tab.finished = false
        } else if previous != .idle, !(isFocused && tab.id == selectedTabID) {
            tab.finished = true
        }
    }

    /// Selects the tab at a numbered position. A closed parent there isn't
    /// a tab of this window, so its identity is returned for the caller to
    /// open, which may focus another window that has it.
    func select(index: Int, in placement: SessionTabPlacement) -> SessionIdentity? {
        let numbered = numberedRows(placement)
        guard numbered.indices.contains(index) else { return nil }
        switch numbered[index] {
        case .tab(let tab):
            select(tab)
            return nil
        case .closedParent(let key, _):
            return Self.identity(treeKey: key)
        }
    }

    func selectAdjacent(_ offset: Int, in placement: SessionTabPlacement) {
        let displayed = navigableTabs(placement)
        if let current = displayed.firstIndex(where: { $0.id == selectedTabID }) {
            guard displayed.count > 1 else { return }
            select(displayed[(current + offset + displayed.count) % displayed.count])
            return
        }
        // The selected tab is folded away: step from its place among every
        // tab to the nearest one shown that way.
        let all = placement == .side ? familyOrder : tabs
        guard let position = all.firstIndex(where: { $0.id == selectedTabID }) else { return }
        let shown = Set(displayed.map(\.id))
        let after = Array(all[(position + 1)...]), before = Array(all[..<position])
        let candidates = offset > 0 ? after + before : before.reversed() + after.reversed()
        if let next = candidates.first(where: { shown.contains($0.id) }) { select(next) }
    }

    /// Selects the session's tab. Otherwise the session replaces a selected
    /// launcher, or opens in a new tab after the selected one.
    @discardableResult
    func open(_ identity: SessionIdentity) -> SessionTab {
        if let existing = tab(for: identity) {
            select(existing)
            return existing
        }
        if selectedTab.isLauncher, !identity.session.isEmpty {
            show(identity, in: selectedTab)
            return selectedTab
        }
        let tab = SessionTab(identity: identity, servers: servers)
        tabs.insert(tab, at: selectedIndex + 1)
        selectedTabID = tab.id
        reveal(tab)
        onChange(self)
        return tab
    }

    /// Whether another window has a tab for the session. The registry sets it.
    @ObservationIgnored var showsElsewhere: (SessionIdentity) -> Bool = { _ in false }

    /// Opens each session that `creator`'s session created as a tab after
    /// the creator and the tabs after it that descend from it, in order. The
    /// selection, focus, and collapsed families stay as they are. A session
    /// that already has a tab in any window keeps it where it is.
    func openCreated(_ sessions: [CreatedSessionTabs.Created], by creator: SessionTab) {
        guard !creator.isLauncher, tabs.contains(where: { $0 === creator }) else { return }
        var opened = false
        for created in sessions {
            let identity = SessionIdentity(server: creator.identity.server, session: created.id)
            guard tab(for: identity) == nil, !showsElsewhere(identity) else { continue }
            let tab = SessionTab(identity: identity, servers: servers)
            tab.savedTitle = created.name
            tab.createdBy = creator.identity.session
            tabs.insert(tab, at: endOfFamily(creator))
            opened = true
        }
        if opened { onChange(self) }
    }

    /// The index just past `ancestor` and the tabs right after it that descend from it.
    private func endOfFamily(_ ancestor: SessionTab) -> Int {
        guard var index = tabs.firstIndex(where: { $0 === ancestor }) else { return tabs.count }
        index += 1
        while index < tabs.count, descends(tabs[index], from: ancestor) { index += 1 }
        return index
    }

    /// Whether `tab`'s session came from `ancestor`'s, through sessions open
    /// in this window or, for those closed, its server's catalog.
    private func descends(_ tab: SessionTab, from ancestor: SessionTab) -> Bool {
        guard tab.identity.server == ancestor.identity.server else { return false }
        var parent = tab.parentSessionID
        var visited: Set<String> = [tab.identity.session]
        while let session = parent, visited.insert(session).inserted {
            if session == ancestor.identity.session { return true }
            let identity = SessionIdentity(server: tab.identity.server, session: session)
            parent = self.tab(for: identity)?.parentSessionID ?? catalogEntry(identity)?.parentSessionID
        }
        return false
    }

    /// Opens a launcher tab, reusing an open one.
    func openLauncher() {
        if let launcher = tabs.first(where: \.isLauncher) {
            select(launcher)
        } else {
            open(launcherIdentity)
        }
    }

    /// Points a launcher at another server's sessions. Later launchers open
    /// on that server too.
    func point(_ tab: SessionTab, at server: String) {
        guard tab.isLauncher, tabs.contains(where: { $0 === tab }), servers.connection(named: server) != nil else { return }
        servers.launcherServer = server
        guard tab.identity.server != server else { return }
        if creatingIn === tab { creatingIn = nil }
        tab.identity = SessionIdentity(server: server, session: "")
        onChange(self)
    }

    /// Opens a session made by the new session form: in the launcher tab that
    /// asked for it, or in a new tab when that launcher has gone.
    func showCreated(_ identity: SessionIdentity, from launcher: SessionTab) {
        if tabs.contains(where: { $0 === launcher }), launcher.isLauncher { show(identity, in: launcher) }
        else { open(identity) }
    }

    /// Points a tab at another session, as when the launcher or chooser picks one.
    func show(_ identity: SessionIdentity, in tab: SessionTab) {
        guard tabs.contains(where: { $0 === tab }), tab.identity != identity else { return }
        if let existing = self.tab(for: identity), existing !== tab {
            close(tab, from: nil)
            select(existing)
            return
        }
        if tab.store?.selectedID != identity.session || tab.store?.serverID != identity.server { release(tab) }
        tab.identity = identity
        tab.savedArrangement = nil
        reveal(tab)
        pruneCollapsed()
        onChange(self)
    }

    /// Closes a tab from `placement`, first asking if that would end
    /// commands running in its terminals.
    func requestClose(_ tab: SessionTab, from placement: SessionTabPlacement) {
        TerminalCloseConfirmation.confirm(tab.store?.busyTerminals ?? [], scope: .sessionTab, in: window) { [weak self, weak tab] in
            if let self, let tab { self.close(tab, from: placement) }
        }
    }

    /// Terminals in this window whose commands are still running.
    var busyTerminals: [TerminalTab] { tabs.flatMap { $0.store?.busyTerminals ?? [] } }

    /// Closes a tab. Closing the last tab leaves a launcher in its place.
    /// Closing the selected tab selects the one after it, or before it at
    /// the end: in family order when closed from the sidebar, otherwise in
    /// tab order. Only the sidebar reorders tabs, into family order first, so
    /// a family whose parent closes stays where it was; elsewhere the order
    /// the user arranged is kept. A close the window makes itself, as when a
    /// tab gives way to another showing the same session, passes nil.
    func close(_ tab: SessionTab, from placement: SessionTabPlacement?) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        closingDeleted.remove(tab.id)
        let order = placement == .side ? familyOrder : tabs
        if placement == .side, order.count == tabs.count { tabs = order }
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        let position = order.firstIndex { $0 === tab } ?? 0
        release(tab)
        tabs.remove(at: index)
        if tabs.isEmpty { tabs = [SessionTab(identity: launcherIdentity, servers: servers)] }
        if selectedTabID == tab.id {
            let next = order[(position + 1)...].first ?? order[..<position].last ?? tabs[0]
            selectedTabID = next.id
            reveal(next)
        }
        pruneCollapsed()
        onChange(self)
    }

    /// Creates the tab's store once its server is connected and keeps it
    /// attached, so background tabs keep streaming status. A store outlives
    /// its server's outages, keeping the tab's drafts and layout.
    @discardableResult
    func store(for tab: SessionTab) -> SessionStore? {
        guard let connection = tab.connection, connection.status.isConnected else { return tab.store }
        return store(for: tab, client: connection.client)
    }

    func store(for tab: SessionTab, client: any SessionClient) -> SessionStore? {
        guard !tab.isLauncher, tab.identity.server == client.serverID else { return nil }
        let route = servers.connection(named: client.serverID)?.route ?? 0
        if let store = tab.store, store.serverID == client.serverID {
            // A watch that gave up, as on a restart's transient errors,
            // resumes once the server is back. Streams opened before the
            // server was repointed still read the old home, so they reattach.
            if tab.attachedRoute != route {
                tab.attachedRoute = route
                store.repointed()
            } else if store.watchStopped {
                store.attach()
            }
            return store
        }
        tab.attachedRoute = route
        let catalog = servers.connection(named: client.serverID)?.catalog.sessions ?? []
        let store = SessionStore(fixture: Fixture(sessions: catalog), client: client, sessionID: tab.identity.session)
        store.serverIsThisMac = { [weak servers = self.servers, weak store] in
            guard let store else { return nil }
            return servers?.isThisMac(store.serverID)
        }
        store.serverUnavailable = { [weak servers = self.servers, weak store] in
            guard let store, let connection = servers?.connection(named: store.serverID) else { return false }
            return connection.status.sessionIssue != nil
        }
        if let arrangement = tab.savedArrangement { store.ui.workspace.restore(arrangement) }
        tab.savedArrangement = nil
        tab.store = store
        tab.recordedStatus = store.tabStatus
        // A session that is gone before it was ever shown, as one a tab
        // restored from last time names, closes its tab and leaves the
        // saved windows. A shown session keeps its transcript instead.
        store.onMissing = { [weak self, weak tab, weak store] in
            guard let self, let tab, let store, tab.store === store else { return }
            self.close(tab, from: nil)
        }
        store.onCreatedSessions = { [weak self, weak tab, weak store] created in
            guard let self, let tab, let store, tab.store === store else { return }
            self.openCreated(created, by: tab)
        }
        store.attach()
        observeStatus(of: tab, store: store)
        observeLayout(of: tab, store: store)
        return store
    }

    /// Attaches every session tab whose server is connected, so background
    /// tabs report their status, and resumes watches that gave up.
    ///
    /// When a window opens, its selected tab attaches first, and the others
    /// wait until that tab's session has opened, or its launcher has listed
    /// its sessions, so their snapshots don't hold up the one on screen. They
    /// wait `backgroundAttachLimit` at most; after that, and from then on,
    /// every tab attaches at once.
    func attachAll() {
        let selected = selectedTab
        store(for: selected)
        if !attachesBackgroundTabs {
            guard selectedTabSettled else {
                scheduleBackgroundAttach()
                return
            }
            attachesBackgroundTabs = true
            backgroundAttach?.cancel()
        }
        for tab in tabs where tab !== selected { store(for: tab) }
    }

    /// Whether every tab attaches, rather than the selected one alone.
    private(set) var attachesBackgroundTabs = false
    /// How long background tabs wait for the selected tab when a window opens.
    static let backgroundAttachLimit: Duration = .seconds(2)
    @ObservationIgnored private var backgroundAttach: Task<Void, Never>?

    /// Whether the selected tab has what it shows, or can't get it now: its
    /// session has opened or failed to, its launcher has listed its sessions,
    /// or its server can't be reached. A server still connecting isn't settled.
    var selectedTabSettled: Bool {
        let tab = selectedTab
        guard let connection = tab.connection else { return true }
        switch connection.status {
        case .connecting, .reconnecting: return false
        case .connected: break
        case .unreachable, .incompatible, .needsPairing, .signInRequired, .hostKeyChanged, .serverStopped: return true
        }
        if tab.isLauncher { return connection.catalog.loaded }
        guard let store = tab.store else { return false }
        return store.opening != .loading
    }

    private func scheduleBackgroundAttach() {
        guard backgroundAttach == nil else { return }
        backgroundAttach = Task { @MainActor [weak self, sleeper] in
            do { try await sleeper(Self.backgroundAttachLimit) } catch { return }
            self?.attachesBackgroundTabs = true
        }
    }

    private func observeStatus(of tab: SessionTab, store: SessionStore) {
        withObservationTracking {
            _ = store.tabStatus
        } onChange: { [weak self, weak tab, weak store] in
            Task { @MainActor in
                guard let self, let tab, let store, tab.store === store else { return }
                self.record(store.tabStatus, for: tab)
                self.observeStatus(of: tab, store: store)
            }
        }
    }

    /// Captures the tab's tile layout shortly after it changes.
    private func observeLayout(of tab: SessionTab, store: SessionStore) {
        withObservationTracking {
            _ = store.ui.workspace.arrangement
        } onChange: { [weak self, weak tab, weak store] in
            Task { @MainActor in
                guard let self, let tab, let store, tab.store === store else { return }
                self.scheduleLayoutCapture()
                self.observeLayout(of: tab, store: store)
            }
        }
    }

    private func scheduleLayoutCapture() {
        layoutCapture?.cancel()
        layoutCapture = Task { @MainActor [weak self, sleeper] in
            try? await sleeper(Self.layoutCaptureDelay)
            guard !Task.isCancelled, let self else { return }
            self.layoutCapture = nil
            self.onChange(self)
        }
    }

    /// Records a session change made inside a tab's own store.
    func storeSelected(_ sessionID: String, in tab: SessionTab) {
        guard !sessionID.isEmpty, tab.identity.session != sessionID else { return }
        let identity = SessionIdentity(server: tab.store?.serverID ?? tab.identity.server, session: sessionID)
        if let existing = self.tab(for: identity), existing !== tab {
            // Another tab already shows that session; keep one tab per session.
            close(tab, from: nil)
            select(existing)
            return
        }
        tab.identity = identity
        onChange(self)
    }

    /// Moves the tabs of a server saved under a new name to that name. Each
    /// reattaches through the renamed server, keeping its drafts, terminals,
    /// and layout.
    func serverRenamed(from name: String, to newName: String) {
        var changed = false
        let connection = servers.connection(named: newName)
        for tab in tabs where tab.identity.server == name {
            if let store = tab.store {
                if let connection {
                    tab.attachedRoute = connection.route
                    store.rebind(to: connection.client)
                } else {
                    tab.savedArrangement = store.ui.workspace.arrangement
                    tab.savedTitle = tab.session?.title ?? tab.savedTitle
                    release(tab)
                }
            }
            tab.identity = SessionIdentity(server: newName, session: tab.identity.session)
            changed = true
        }
        // Folded families and the sidebar's order can name the server's
        // sessions without tabs open, so they follow even when no tab does.
        func renamed(_ key: String) -> String {
            let identity = Self.identity(treeKey: key)
            return identity.server == name ? Self.treeKey(SessionIdentity(server: newName, session: identity.session)) : key
        }
        let folded = Set(collapsed.map(renamed))
        var seen = Set<String>()
        let order = sidebarOrder.map(renamed).filter { seen.insert($0).inserted }
        changed = changed || folded != collapsed || order != sidebarOrder
        guard changed else { return }
        collapsed = folded
        sidebarOrder = order
        onChange(self)
    }

    /// Closes the tabs of a server that is no longer saved; a launcher on it
    /// lists this Mac's sessions instead.
    func serverRemoved(_ name: String) {
        for tab in tabs where tab.identity.server == name {
            if tab.isLauncher {
                tab.identity = launcherIdentity
                onChange(self)
            } else {
                close(tab, from: nil)
            }
        }
    }

    /// Detaches every session when the window closes.
    func closeAll() {
        backgroundAttach?.cancel()
        for tab in tabs { release(tab) }
    }

    private func release(_ tab: SessionTab) {
        tab.store?.detach()
        tab.store?.stop()
        tab.store = nil
        tab.finished = false
        tab.recordedStatus = .idle
    }
}
