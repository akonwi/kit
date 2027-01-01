import SwiftUI

/// The window's tabs and the saved catalog share one tree. Listing a
/// session never attaches it; only selecting the row does.
struct SessionSidebar: View {
    let model: SessionWindowModel
    @Binding var placement: SessionTabPlacement
    @State private var drag = SessionTreeDrag()
    @State private var scroll = ScrollPosition(idType: String.self)
    @State private var overflow = ListOverflow()

    /// A probe can't prompt for SSH credentials or start a stopped
    /// server. Keep the launcher available for those explicit actions.
    static func offersRetry(_ status: ServerStatus, catalogFailed: Bool) -> Bool {
        switch status {
        case .connecting, .signInRequired, .serverStopped: false
        case .connected: catalogFailed
        case .reconnecting, .unreachable, .incompatible, .needsPairing, .hostKeyChanged: true
        }
    }

    static let inset: CGFloat = 8
    static let rowGap: CGFloat = 1
    static let titleInset: CGFloat = 22
    static let trailingInset: CGFloat = 10
    /// How far the list fades at an edge with rows hidden past it.
    static let fade: CGFloat = 24

    var body: some View {
        let connected = model.servers.connections.filter(\.status.isConnected)
        VStack(spacing: 0) {
            Color.clear.frame(maxWidth: .infinity).frame(height: SessionChrome.rowHeight + 16)
                .background(WindowTitlebarRegion())
            // The list works out its rows itself, so scrolling, which
            // changes this view's state, doesn't rebuild the inventory.
            KitScrollView { SessionSidebarList(model: model, drag: drag) }
            .scrollPosition($scroll)
            .onScrollGeometryChange(for: SessionTreeDrag.Viewport.self) {
                SessionTreeDrag.Viewport(visible: $0.visibleRect, contentHeight: $0.contentSize.height)
            } action: { _, viewport in
                drag.viewport = viewport
                overflow = ListOverflow(visible: viewport.visible, contentHeight: viewport.contentHeight)
            }
            // Fades the edges where rows are scrolled out of view, as the
            // tab strips do.
            .mask {
                TabStripEdgeMask(hiddenBefore: overflow.hiddenAbove, hiddenAfter: overflow.hiddenBelow,
                                 leading: Self.fade, trailing: Self.fade, axis: .vertical)
            }
            HStack(spacing: 8) {
                AppUpdateChip()
                Spacer(minLength: 0)
                SessionTabPlacementToggle(placement: $placement)
            }
            .padding(.leading, 8).padding(.trailing, 4)
            .frame(height: 32)
        }
        .padding(.horizontal, Self.inset).padding(.bottom, 10)
        .background(DragCancellation(active: drag.id != nil) { drag.cancel() })
        .onAppear {
            let position = $scroll
            drag.scroll = { position.wrappedValue.scrollTo(y: $0) }
        }
        // Its gesture never ends when the sidebar goes mid-drag, as when
        // it's hidden, so the drag and any autoscroll end here.
        .onDisappear { drag.abandon() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sessions")
        .task(id: connected.map { Route(name: $0.name, route: $0.route) }) {
            await refresh(connected)
        }
    }

    private struct Route: Equatable { let name: String; let route: Int }

    private func refresh(_ servers: [ServerConnection]) async {
        guard !servers.isEmpty else { return }
        while !Task.isCancelled {
            await withTaskGroup(of: Void.self) { group in
                for server in servers { group.addTask { await server.catalog.refreshSidebar() } }
            }
            do { try await Task.sleep(for: SessionCatalog.sidebarRefreshInterval) } catch { return }
        }
    }
}

/// The sidebar's rows: the inventory in the sidebar's order.
private struct SessionSidebarList: View {
    @Environment(\.mica) private var theme
    @Environment(\.sessionNavigation) private var navigation
    let model: SessionWindowModel
    let drag: SessionTreeDrag

    var body: some View {
        let servers = model.servers.connections
        let connected = servers.filter(\.status.isConnected)
        let stale = Set(servers.filter { !$0.status.isConnected || $0.catalog.error != nil }.map(\.name))
        let tabs = model.tabs.filter { !$0.isLauncher }
        let launchers = model.tabs.filter(\.isLauncher)
        let entries = model.sidebarEntries
        let order = model.sidebarKeys(entries)
        let all = SessionSidebarInventory.rows(entries, order: order, collapsed: model.collapsed)
        let grouped = model.groupsByServer
        // While grouped, the rows in the order shown, without folded servers'.
        let rows = model.sidebarGrouped(all, id: \.id, collapsed: model.collapsed)
        let activity = activity(connected: connected, tabs: tabs, stale: stale)
        let dragged = drag.family(in: rows)
        let numbers = model.tabNumberHints(.side)
        let context = RowContext(activity: activity, stale: stale, connected: Set(connected.map(\.name)),
                                 numbers: numbers, dragged: dragged)
        LazyVStack(alignment: .leading, spacing: SessionSidebar.rowGap) {
            if grouped {
                let sections = SessionSidebarInventory.sections(all, id: \.id, servers: model.sidebarServers)
                ForEach(Array(sections.enumerated()), id: \.element.server) { index, section in
                    serverSection(section, first: index == 0, launchers: launchers.filter { $0.identity.server == section.server },
                                  context: context)
                }
            } else {
                ForEach(servers.filter { stale.contains($0.name) && $0.status != .connecting }) { server in
                    serverNotice(server)
                }
                ForEach(launchers) { launcher($0, numbers: numbers) }
                if rows.isEmpty && launchers.isEmpty {
                    if servers.contains(where: Self.loading) { message("Loading sessions…") }
                    else if connected.contains(where: { $0.catalog.loaded && $0.catalog.error == nil }) { message("No sessions") }
                }
                ForEach(rows, id: \.id) { row in inventoryRow(row, context: context) }
            }
        }
        // On the list rather than each row, so a drag outlives its
        // row scrolling out of view.
        .simultaneousGesture(reorder(rows: rows))
        .coordinateSpace(.named(SessionTreeDrag.space))
        .overlay(alignment: .topLeading) { SessionTreeDropMarker(drag: drag, rows: rows) }
        .onChange(of: order, initial: true) { _, keys in model.rememberSidebarOrder(keys) }
    }

    /// The space before each server's section but the first.
    static let sectionGap: CGFloat = 10

    /// Whether a server is listing its sessions for the first time.
    static func loading(_ server: ServerConnection) -> Bool {
        server.status == .connecting || (server.status.isConnected && !server.catalog.loaded && server.catalog.error == nil)
    }

    /// What every row of one pass over the list shares.
    private struct RowContext {
        let activity: [String: SessionTabStatus]
        let stale: Set<String>
        let connected: Set<String>
        let numbers: TabShortcutNumbers
        let dragged: Set<String>
    }

    /// A server's header, then its rows unless it's folded.
    @ViewBuilder
    private func serverSection(_ section: SessionSidebarInventory.Section<SessionSidebarInventory.Tree.Row>,
                               first: Bool, launchers: [SessionTab], context: RowContext) -> some View {
        let server = model.servers.connection(named: section.server)
        let folded = model.isServerFolded(section.server)
        header(section, server: server, folded: folded, context: context)
            .padding(.top, first ? 0 : Self.sectionGap)
        if !folded {
            ForEach(launchers) { launcher($0, numbers: context.numbers) }
            if section.rows.isEmpty, let server, Self.loading(server) {
                // At the title lane, under the header it belongs to.
                Text("Loading sessions…").font(.kit(size: 12)).foregroundStyle(theme.muted)
                    .padding(.leading, SessionSidebar.titleInset).frame(height: SessionSidebarServerHeader.height)
            }
            ForEach(section.rows, id: \.id) { row in inventoryRow(row, context: context) }
        }
    }

    private func header(_ section: SessionSidebarInventory.Section<SessionSidebarInventory.Tree.Row>,
                        server: ServerConnection?, folded: Bool, context: RowContext) -> SessionSidebarServerHeader {
        let stale = context.stale.contains(section.server)
        var issue: String?
        var retry: (() -> Void)?
        var newSession: (() -> Void)?
        if let server {
            if stale && server.status != .connecting {
                issue = Self.issue(server)
            }
            if SessionSidebar.offersRetry(server.status, catalogFailed: server.catalog.error != nil) {
                retry = { Self.retry(server) }
            } else if LauncherServerOption.available(server.status) {
                newSession = { [model] in model.newSession(on: server.name) }
            }
        }
        return SessionSidebarServerHeader(
            title: server?.isLocal == true ? Self.localTitle : section.server,
            issue: issue, retry: retry, newSession: newSession, folded: folded,
            showingNumbers: context.numbers != .none,
            marker: folded && !stale ? rollUp(section.rows, context: context) : nil,
            toggle: { [model] in model.toggleServerFolded(section.server) })
    }

    /// The local server's header.
    static let localTitle = "This Mac"

    /// Why a server's sessions aren't live: it can't be reached or needs
    /// the user, a missed check is being retried, or its list didn't load.
    static func issue(_ server: ServerConnection) -> String {
        server.status.isConnected ? "Couldn’t load sessions" : server.status.sessionIssue ?? "Reconnecting…"
    }

    /// Loads a connected server's list again, or checks the server now.
    static func retry(_ server: ServerConnection) {
        if server.status.isConnected { Task { await server.catalog.refreshSidebar(force: true) } } else { server.checkNow() }
    }

    /// The most urgent marker among a folded server's rows and the tabs
    /// their folded families hide.
    private func rollUp(_ rows: [SessionSidebarInventory.Tree.Row], context: RowContext) -> SessionTabStatus? {
        let keys = rows.flatMap { [$0.id] + $0.hiddenTabs.map(\.id) }
        return SessionTabStatus.mostUrgent(keys.compactMap { context.activity[$0] })
    }

    /// Dragging a row moves its family among its siblings. Holding the
    /// pointer near the list's top or bottom edge scrolls it.
    private func reorder(rows: [SessionSidebarInventory.Tree.Row]) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(SessionTreeDrag.space))
            .onChanged { value in
                drag.changed(from: value.startLocation.y, to: value.location.y, rows: rows)
            }
            .onEnded { value in
                if let (id, target) = drag.end(y: value.location.y, rows: rows) {
                    model.moveSidebarFamily(id, beside: target.id, after: target.after)
                }
            }
    }

    private func activity(connected: [ServerConnection], tabs: [SessionTab], stale: Set<String>) -> [String: SessionTabStatus] {
        var statuses: [String: SessionTabStatus] = [:]
        for server in connected where !stale.contains(server.name) {
            for (id, status) in server.catalog.sidebarActivity {
                statuses[SessionWindowModel.treeKey(SessionIdentity(server: server.name, session: id))] = status
            }
        }
        for tab in tabs where !tab.opening && !stale.contains(tab.identity.server) {
            statuses[SessionWindowModel.treeKey(tab.identity)] = tab.status
        }
        return statuses
    }

    private func message(_ title: String) -> some View {
        Text(title).font(.kit(size: 13)).foregroundStyle(theme.muted).padding(8)
    }

    private func serverNotice(_ server: ServerConnection) -> some View {
        HStack {
            let reason = Self.issue(server)
            Text(server.name == SessionWindowModel.defaultServer ? reason : "\(server.name) · \(reason)")
                .font(.kit(size: 11)).foregroundStyle(theme.muted).lineLimit(2)
            Spacer(minLength: 0)
            Button("Retry") { Self.retry(server) }
            .buttonStyle(.plain).font(.kit(size: 11)).foregroundStyle(theme.accent)
        }
        .padding(8)
    }

    /// A session's row, which a drag can move.
    @ViewBuilder
    private func inventoryRow(_ row: SessionSidebarInventory.Tree.Row, context: RowContext) -> some View {
        let identity = SessionWindowModel.identity(treeKey: row.id)
        let tab = model.tab(for: identity)
        if let session = row.tab {
            inventoryRow(row, session: session, activity: context.activity, identity: identity, tab: tab,
                         numbers: context.numbers, connected: context.connected.contains(identity.server))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(SessionTreeDrag.space)) } action: {
                    drag.frames[row.id] = $0
                }
                .onDisappear { drag.frames[row.id] = nil }
                .opacity(context.dragged.contains(row.id) ? 0.4 : 1)
        }
    }

    private func inventoryRow(_ row: SessionSidebarInventory.Tree.Row, session: SessionExcerpt, activity: [String: SessionTabStatus], identity: SessionIdentity, tab: SessionTab?, numbers: TabShortcutNumbers, connected: Bool) -> some View {
        let hidden = SessionTabStatus.mostUrgent(row.hiddenTabs.compactMap { activity[$0.id] })
        let current = tab?.id == model.selectedTabID
        let elsewhere = tab == nil && model.showsElsewhere(identity)
        let status = activity[row.id] ?? .idle
        let openState: String? = current ? "Current" : tab != nil ? "Open" : elsewhere ? "Other window" : nil
        let open = {
            model.sidebarPeek.close()
            navigation.openSession(identity)
        }
        let enabled = connected || tab != nil || elsewhere
        let menu = tab.map { model.menuItems(for: $0) } ?? model.menuItems(closedParent: row.id)
        return SessionSidebarInventoryRow(title: session.title, depth: row.depth,
            server: row.depth == 0 ? identity.serverLabel : nil,
            selected: current, openState: openState, number: tab.flatMap { numbers.tabs[$0.id] }, showingNumbers: numbers != .none,
            status: status, hidden: hidden,
            collapsed: row.collapsed, toggle: row.hasChildren ? { model.toggleCollapsed(row.id) } : nil,
            enabled: enabled, open: open)
            .help([session.title, identity.serverLabel, session.cwd ?? session.workspace, status.label].compactMap { $0 }.joined(separator: " · "))
            .sessionTabMenu(menu,
                            rename: { model.requestCatalogAction(.rename, for: identity) },
                            close: { if let tab { model.requestClose(tab, from: .side) } },
                            delete: { model.requestCatalogAction(.delete, for: identity) })
    }

    private func launcher(_ tab: SessionTab, numbers: TabShortcutNumbers) -> some View {
        let current = tab.id == model.selectedTabID
        return SessionSidebarInventoryRow(title: tab.title, depth: 0, server: nil,
            selected: current, openState: current ? "Current" : "Open", number: numbers.tabs[tab.id], showingNumbers: numbers != .none,
            status: .idle, hidden: nil, collapsed: false, toggle: nil, enabled: true,
            open: { model.sidebarPeek.close(); model.select(tab) })
            .sessionTabMenu(model.menuItems(for: tab), rename: {}, close: { model.requestClose(tab, from: .side) }, delete: {})
    }

}

/// One mark for the whole family; VoiceOver distinguishes a hidden child
/// from the parent even if both are active.
enum SessionSidebarMarker {
    static func shown(status: SessionTabStatus, hidden: SessionTabStatus?) -> SessionTabStatus {
        if hidden == .awaitingResponse { return .awaitingResponse }
        return status == .idle ? hidden ?? .idle : status
    }

    static func accessibilityValue(openState: String?, status: SessionTabStatus,
                                   secondary: String?, hidden: SessionTabStatus?) -> String {
        [openState, status.label, secondary, hidden?.label.map { "Child session: \($0)" }].compactMap { $0 }.joined(separator: ", ")
    }
}

/// While ⌘ is held even unnumbered rows and server headers reserve the
/// number slot, so the status column stays aligned.
private struct SessionSidebarTrailing: View {
    let status: SessionTabStatus
    let showingNumbers: Bool
    let number: Int?

    var body: some View {
        HStack(spacing: 5) {
            SessionTabStatusMarker(status: status)
            if let number { TabNumberHint(number: number) }
            else if showingNumbers { Color.clear.frame(width: TabNumberHint.size, height: TabNumberHint.size) }
        }
    }
}

private struct SessionSidebarInventoryRow: View {
    @Environment(\.mica) private var theme
    let title: String
    let depth: Int
    /// Another server's name, which VoiceOver reads; the row doesn't show it.
    let server: String?
    let selected: Bool
    let openState: String?
    let number: Int?
    let showingNumbers: Bool
    let status: SessionTabStatus
    let hidden: SessionTabStatus?
    let collapsed: Bool
    let toggle: (() -> Void)?
    let enabled: Bool
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            if let toggle {
                ChromeIconButton(icon: collapsed ? .caretRight : .caretDown, size: 10, frame: 20,
                                 help: collapsed ? "Show child sessions" : "Hide child sessions", action: toggle)
                    .frame(width: SessionSidebar.titleInset, alignment: .trailing)
            } else {
                Color.clear.frame(width: SessionSidebar.titleInset).accessibilityHidden(true)
            }
            Button(action: open) {
                HStack(spacing: 5) {
                    Text(title).font(.kit(size: 14)).lineLimit(1).truncationMode(.tail)
                        .foregroundStyle(!enabled ? theme.muted : theme.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    SessionSidebarTrailing(status: SessionSidebarMarker.shown(status: status, hidden: hidden),
                                           showingNumbers: showingNumbers, number: number)
                }
                .frame(height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .accessibilityLabel(title)
            .accessibilityValue(SessionSidebarMarker.accessibilityValue(openState: openState, status: status,
                                                                       secondary: server, hidden: hidden))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .padding(.leading, CGFloat(min(depth, SessionTreeRails.maximumLevel)) * 12)
        .padding(.trailing, SessionSidebar.trailingInset)
        .background(selected ? theme.frameHover : hovering ? theme.text.opacity(0.04) : .clear, in: Capsule())
        .onHover { hovering = $0 && enabled }
    }
}

/// A server's header in the sidebar grouped by server: a server icon, its
/// name with a chevron after it, and either Retry or + for a new session.
/// Clicking it folds the server; folded, it shows its rows' most urgent
/// marker. Hover only paints the header.
private struct SessionSidebarServerHeader: View {
    @Environment(\.mica) private var theme
    let title: String
    let issue: String?
    let retry: (() -> Void)?
    let newSession: (() -> Void)?
    let folded: Bool
    let showingNumbers: Bool
    let marker: SessionTabStatus?
    let toggle: () -> Void
    @State private var hovering = false

    static let height: CGFloat = 30

    var body: some View {
        HStack(spacing: 4) {
            Button(action: toggle) {
                HStack(spacing: 0) {
                    // In the family caret's lane, so the name lines up
                    // with the titles of the server's rows.
                    IconView(.hardDrives, size: 13).foregroundStyle(theme.muted)
                        .frame(width: SessionSidebar.titleInset)
                    HStack(spacing: 4) {
                        Text(title).font(.kit(size: 12, weight: .semibold))
                            .foregroundStyle(hovering ? theme.text : theme.muted)
                            .lineLimit(1).truncationMode(.tail)
                        IconView(folded ? .caretRight : .caretDown, size: 10).foregroundStyle(theme.muted)
                            .accessibilityHidden(true)
                        if let issue {
                            IconView(.warning, size: 13).foregroundStyle(theme.warning)
                                .help(issue).accessibilityHidden(true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help([title, issue].compactMap { $0 }.joined(separator: " · "))
            .accessibilityLabel(title)
            .accessibilityValue([issue, folded ? "Folded" : nil, marker?.label].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(.isHeader)
            .accessibilityHint(folded ? "Shows this server’s sessions" : "Hides this server’s sessions")
            if let retry {
                Button(action: retry) {
                    Text("Retry").font(.kit(size: 12, weight: .medium)).lineLimit(1)
                        .foregroundStyle(theme.text)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(theme.frameHover, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry \(title)")
            } else {
                if let newSession {
                    ChromeIconButton(icon: .plus, size: 13, frame: 24, help: "New session on \(title)", action: newSession)
                        .background(theme.surface.opacity(0.65), in: Circle())
                        .overlay { Circle().strokeBorder(theme.border, lineWidth: 0.5).allowsHitTesting(false) }
                }
                SessionSidebarTrailing(status: marker ?? .idle, showingNumbers: showingNumbers, number: nil)
            }
        }
        .padding(.trailing, SessionSidebar.trailingInset)
        .frame(height: Self.height)
        .background(hovering ? theme.text.opacity(0.04) : .clear, in: Capsule())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
    }
}

/// A family being dragged among its siblings in the sidebar.
@MainActor @Observable
final class SessionTreeDrag {
    struct Target: Equatable {
        let id: String
        let after: Bool
    }

    static let space = "SessionSidebar"
    /// The dragged row.
    private(set) var id: String?
    private(set) var target: Target?
    /// Where each visible row sits in the list. Not observed: geometry
    /// changes shouldn't re-render the list.
    @ObservationIgnored var frames: [String: CGRect] = [:]
    /// A row whose drag was cancelled with Esc; its gesture ignores the rest
    /// of the drag.
    @ObservationIgnored private var cancelled: String?
    /// The row the drag started on, until it ends.
    @ObservationIgnored private var pressed: String?
    /// Where in the list the drag started.
    @ObservationIgnored private var origin: CGFloat = 0
    /// The latest rows, for targets found while the list scrolls itself.
    @ObservationIgnored private var rows: [SessionSidebarInventory.Tree.Row] = []

    /// The list's visible part, in its own coordinates, and its height.
    struct Viewport: Equatable {
        var visible: CGRect = .zero
        var contentHeight: CGFloat = 0
    }
    @ObservationIgnored var viewport = Viewport()
    /// Scrolls the list to a content offset.
    @ObservationIgnored var scroll: ((CGFloat) -> Void)?
    /// The pointer's distance below the list's visible top.
    @ObservationIgnored private var pointer: CGFloat = 0
    @ObservationIgnored private var autoscroll: Task<Void, Never>?

    /// How close to an edge, in points, the pointer starts scrolling, and
    /// the most it scrolls per frame.
    static let edge: CGFloat = 28
    static let maximumStep: CGFloat = 14

    /// How far to scroll this frame for the pointer at `y`, in a drag that
    /// started at `origin`: toward the edge it's near, faster the closer it
    /// is or the further past it. A drag that starts near an edge scrolls
    /// toward it only once it has moved that way.
    static func autoscrollStep(y: CGFloat, visible: CGRect, from origin: CGFloat) -> CGFloat {
        guard visible.height > 2 * edge else { return 0 }
        if y < visible.minY + edge, y < origin { return -maximumStep * min(1, (visible.minY + edge - y) / edge) }
        if y > visible.maxY - edge, y > origin { return maximumStep * min(1, (y - visible.maxY + edge) / edge) }
        return 0
    }

    /// The row a drag that starts at `y` moves.
    func row(at y: CGFloat, in rows: [SessionSidebarInventory.Tree.Row]) -> String? {
        rows.first { frames[$0.id].map { $0.minY <= y && y <= $0.maxY } == true }?.id
    }

    /// Follows the pointer, starting from the row under the drag's start.
    func changed(from start: CGFloat, to y: CGFloat, rows: [SessionSidebarInventory.Tree.Row]) {
        if pressed == nil {
            pressed = row(at: start, in: rows) ?? ""
            origin = start
        }
        guard let pressed, !pressed.isEmpty else { return }
        self.rows = rows
        update(pressed, y: y, rows: rows)
        pointer = y - viewport.visible.minY
        follow()
    }

    /// Scrolls while the pointer is near an edge, keeping the target under it.
    private func follow() {
        guard autoscroll == nil, id != nil,
              Self.autoscrollStep(y: viewport.visible.minY + pointer, visible: viewport.visible, from: origin) != 0 else { return }
        autoscroll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let id = self.id else { return }
                let top = self.viewport.visible.minY
                let step = Self.autoscrollStep(y: top + self.pointer, visible: self.viewport.visible, from: self.origin)
                let next = min(max(top + step, 0), max(0, self.viewport.contentHeight - self.viewport.visible.height))
                guard step != 0, next != top else { self.autoscroll = nil; return }
                self.scroll?(next)
                // Assume the offset took; the next geometry change corrects it.
                self.viewport.visible.origin.y = next
                self.update(id, y: next + self.pointer, rows: self.rows)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    /// Whether the list is scrolling itself toward an edge.
    var scrolling: Bool { autoscroll != nil }

    /// Forgets a drag whose list went away before its gesture ended.
    func abandon() {
        stopScrolling()
        id = nil
        target = nil
        pressed = nil
        cancelled = nil
    }

    private func stopScrolling() {
        autoscroll?.cancel()
        autoscroll = nil
    }

    /// The dragged family's row IDs.
    func family(in rows: [SessionSidebarInventory.Tree.Row]) -> Set<String> {
        guard let id else { return [] }
        let layout = layout(for: rows)
        guard let index = layout.index[id] else { return [] }
        return Set(layout.ids[index..<layout.end[index]])
    }

    /// Each row's parent and the end of its family, worked out once for a
    /// list rather than rescanned on every pointer move.
    struct Layout {
        let ids: [String]
        let index: [String: Int]
        let parent: [Int?]
        /// Where each row's family ends: the index after its last descendant.
        let end: [Int]
        /// Each parent's children in order, top-level rows under nil.
        let children: [Int?: [Int]]

        init(_ rows: [SessionSidebarInventory.Tree.Row]) {
            ids = rows.map(\.id)
            index = Dictionary(ids.enumerated().map { ($1, $0) }) { first, _ in first }
            var parent = [Int?](repeating: nil, count: rows.count)
            var end = [Int](repeating: rows.count, count: rows.count)
            var children: [Int?: [Int]] = [:]
            var open: [Int] = []
            for row in rows.indices {
                while let last = open.last, rows[last].depth >= rows[row].depth {
                    end[last] = row
                    open.removeLast()
                }
                parent[row] = open.last
                children[open.last, default: []].append(row)
                open.append(row)
            }
            self.parent = parent
            self.end = end
            self.children = children
        }
    }

    @ObservationIgnored private var cachedLayout: Layout?

    func layout(for rows: [SessionSidebarInventory.Tree.Row]) -> Layout {
        if let cachedLayout, cachedLayout.ids.count == rows.count, cachedLayout.ids.elementsEqual(rows.lazy.map(\.id)) {
            return cachedLayout
        }
        let layout = Layout(rows)
        cachedLayout = layout
        return layout
    }

    func update(_ id: String, y: CGFloat, rows: [SessionSidebarInventory.Tree.Row]) {
        guard cancelled != id else { return }
        self.id = id
        let next = resolve(id, y: y, rows: rows)
        if target != next { target = next }
    }

    /// Ends the drag, returning the dragged row and where to drop it.
    func end(y: CGFloat, rows: [SessionSidebarInventory.Tree.Row]) -> (String, Target)? {
        defer { id = nil; target = nil; cancelled = nil; pressed = nil; stopScrolling() }
        guard let pressed, !pressed.isEmpty, cancelled != pressed,
              let target = resolve(pressed, y: y, rows: rows) else { return nil }
        return (pressed, target)
    }

    func cancel() -> Bool {
        guard let id else { return false }
        cancelled = id
        stopScrolling()
        self.id = nil
        target = nil
        return true
    }

    /// The sibling family under the pointer, and which half of it. A
    /// family's siblings share its server: a top-level family moves only
    /// within its server's section.
    func resolve(_ id: String, y: CGFloat, rows: [SessionSidebarInventory.Tree.Row]) -> Target? {
        let layout = layout(for: rows)
        guard let index = layout.index[id] else { return nil }
        let server = SessionWindowModel.identity(treeKey: id).server
        let spans: [(id: String, span: ClosedRange<CGFloat>)] = layout.children[layout.parent[index], default: []].compactMap { sibling in
            guard SessionWindowModel.identity(treeKey: layout.ids[sibling]).server == server,
                  let span = span(of: sibling, in: layout) else { return nil }
            return (layout.ids[sibling], span)
        }
        // In the gap between siblings, insert before the next one.
        guard let hit = spans.first(where: { y <= $0.span.upperBound }) ?? spans.last,
              hit.id != id else { return nil }
        return Target(id: hit.id, after: y > (hit.span.lowerBound + hit.span.upperBound) / 2)
    }

    /// Where a family sits: from its row's top to its last laid-out row's
    /// bottom. A family whose row isn't laid out has none.
    private func span(of row: Int, in layout: Layout) -> ClosedRange<CGFloat>? {
        guard let top = frames[layout.ids[row]],
              let bottom = (row..<layout.end[row]).reversed().lazy.compactMap({ self.frames[layout.ids[$0]] }).first else { return nil }
        return top.minY...bottom.maxY
    }

    /// Where the marker for a target goes: the family's leading edge, and
    /// the gap before or after it.
    func marker(for target: Target, rows: [SessionSidebarInventory.Tree.Row]) -> CGPoint? {
        let layout = layout(for: rows)
        guard let index = layout.index[target.id], let left = frames[target.id]?.minX,
              let span = span(of: index, in: layout) else { return nil }
        let halfGap = SessionSidebar.rowGap / 2
        return CGPoint(x: left + CGFloat(min(rows[index].depth, SessionTreeRails.maximumLevel)) * 12,
                       y: target.after ? span.upperBound + halfGap : span.lowerBound - halfGap)
    }
}

/// The line where a dragged family will land.
struct SessionTreeDropMarker: View {
    @Environment(\.mica) private var theme
    let drag: SessionTreeDrag
    let rows: [SessionSidebarInventory.Tree.Row]

    var body: some View {
        GeometryReader { proxy in
            if let target = drag.target, let point = drag.marker(for: target, rows: rows) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(theme.accent)
                    .frame(width: max(proxy.size.width - point.x, 0), height: 2)
                    .offset(x: point.x, y: Self.lineTop(point.y, height: proxy.size.height))
            }
        }
        .allowsHitTesting(false)
    }

    /// The 2 pt line's top for a gap at `y`, kept inside the list so the
    /// gap before the first row or after the last one doesn't clip it.
    static func lineTop(_ y: CGFloat, height: CGFloat) -> CGFloat {
        min(max(y - 1, 0), max(height - 2, 0))
    }
}
