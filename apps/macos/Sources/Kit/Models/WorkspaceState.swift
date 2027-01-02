import AppKit
import KitConversationUI
import Observation
@preconcurrency import CodeEditSourceEditor
import KitMermaidScene
import KitTerminal

struct WorkspaceFixture: Decodable {
    let files: [PreviewFile]
    let scratchpad: String
}

struct PreviewFile: Decodable, Identifiable {
    var id: String { path }
    let path: String
    let content: String
    let patch: String
    var beforeContent: String? = nil
}

enum WorkspacePane: Hashable, Identifiable {
    case conversation, review, scratchpad, agent(String), file(String)
    /// A file anywhere on the session's server, by absolute or `~/` path,
    /// read through the server (ADR 0050). Its lines take annotations as a
    /// workspace file's do (ADR 0087).
    case hostFile(String)
    /// A file on this Mac, by absolute path, read by the app; view-only.
    case localFile(String)
    /// A transcript image, by its attachment ID and filename.
    case image(id: String, filename: String)
    /// A browser tab. Each is its own instance; the workspace holds its page.
    case browser(UUID)
    /// A terminal tab. Each is its own instance; the workspace holds its shell.
    case terminal(UUID)
    /// A Mermaid diagram from the transcript. The workspace holds its
    /// source, which lives in a message, so the tab isn't restored.
    case diagram(UUID)
    /// A background task's Log tab, one per key, which shows the key's
    /// latest run (ADR 0091).
    case task(String)
    var id: String {
        switch self {
        case .conversation: "conversation"
        case .review: "review"
        case .scratchpad: "scratchpad"
        case .agent(let name): "agent:" + name
        case .file(let path): "file:" + path
        case .hostFile(let path): "host-file:" + path
        case .localFile(let path): "local-file:" + path
        case .image(let id, let filename): "image:" + id + ":" + filename
        case .browser(let id): "browser:" + id.uuidString.lowercased()
        case .terminal(let id): "terminal:" + id.uuidString.lowercased()
        case .diagram(let id): "diagram:" + id.uuidString.lowercased()
        case .task(let key): "task:" + key
        }
    }
    /// The pane's name. A browser tab's is its page's and a terminal's its
    /// shell's; see `WorkspaceState.title(of:)`.
    var title: String {
        switch self {
        case .conversation: "Agent"
        case .review: "Diff"
        case .scratchpad: "Scratchpad"
        case .agent(let name): name
        case .file(let path): URL(fileURLWithPath: path).lastPathComponent
        case .hostFile(let path), .localFile(let path): path == "~" ? "~" : (path as NSString).lastPathComponent
        case .image(_, let filename): filename
        case .browser: "Browser"
        case .terminal: "Terminal"
        case .diagram: "Diagram"
        case .task(let key): key
        }
    }
    var closable: Bool { self != .conversation }
    /// Whether the pane's view is built only once the pane is first on
    /// screen. The conversation, terminals, and browsers are always built:
    /// they hold the session's composer, shells, and pages.
    var buildsWhenShown: Bool {
        switch self {
        case .conversation, .terminal, .browser: false
        default: true
        }
    }
    /// Whether the pane is a Markdown file, which shows rendered.
    /// Whether the pane is a file tab: a workspace, host, or local file.
    var isFile: Bool {
        switch self {
        case .file, .hostFile, .localFile: true
        default: false
        }
    }

    var isMarkdown: Bool {
        switch self {
        case .file(let path), .hostFile(let path), .localFile(let path): MarkdownFiles.isMarkdown(path)
        default: false
        }
    }

    /// The pane with this identity, or nil for an unknown or empty one.
    init?(id: String) {
        switch id {
        case "conversation": self = .conversation
        case "review": self = .review
        case "scratchpad": self = .scratchpad
        default:
            if id.hasPrefix("agent:"), id.count > 6 { self = .agent(String(id.dropFirst(6))) }
            else if id.hasPrefix("task:"), BackgroundTaskRecord.validKey(String(id.dropFirst(5))) { self = .task(String(id.dropFirst(5))) }
            else if id.hasPrefix("file:"), id.count > 5 { self = .file(String(id.dropFirst(5))) }
            else if id.hasPrefix("host-file:"), id.count > 10 { self = .hostFile(String(id.dropFirst(10))) }
            else if id.hasPrefix("local-file:"), id.count > 11 { self = .localFile(String(id.dropFirst(11))) }
            else if id.hasPrefix("browser:") {
                guard let uuid = UUID(uuidString: String(id.dropFirst(8))) else { return nil }
                self = .browser(uuid)
            }
            else if id.hasPrefix("terminal:") {
                guard let uuid = UUID(uuidString: String(id.dropFirst(9))) else { return nil }
                self = .terminal(uuid)
            }
            else if id.hasPrefix("image:") {
                // Attachment IDs never contain a colon; filenames may.
                let rest = id.dropFirst(6)
                guard let colon = rest.firstIndex(of: ":"), colon > rest.startIndex,
                      rest.index(after: colon) < rest.endIndex else { return nil }
                self = .image(id: String(rest[..<colon]), filename: String(rest[rest.index(after: colon)...]))
            }
            else { return nil }
        }
    }
}

/// A leaf of the workspace's split tree: a tab group of panes.
struct WorkspaceTile: Equatable {
    var panes: [WorkspacePane]
    var selected: WorkspacePane
}

@MainActor @Observable
final class WorkspaceState {
    let fixture: WorkspaceFixture
    var fileIndex = FileIndexCache()
    let filePreviews = FilePreviewCache()
    let diff: DiffState
    /// Every open pane in the order it was opened. Views key pane content by
    /// this list so moving a pane between tiles never remounts it.
    private(set) var panes: [WorkspacePane] = [.conversation]
    private(set) var root: TileTree
    private(set) var tiles: [UUID: WorkspaceTile]
    private(set) var focusedTile: UUID
    /// The tile filling the workspace, if one is zoomed.
    private(set) var zoomedTile: UUID?
    /// Panes that have been on screen. Not observed: it changes as panes
    /// are shown, which re-renders the workspace already.
    @ObservationIgnored private var shownPanes: Set<WorkspacePane> = []
    /// The tab being dragged, if any.
    var tabDrag: TabDrag?
    /// A tab whose drag was cancelled with Esc; its gesture ignores the rest
    /// of the drag and drops nothing.
    @ObservationIgnored private(set) var cancelledDrag: WorkspacePane?
    /// The tiles' bounds when last laid out, for spatial focus and keyboard
    /// resizing. Not observed: layout shouldn't re-render the workspace.
    @ObservationIgnored var bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    /// Open browser tabs' pages, by pane.
    private(set) var browsers: [UUID: BrowserTab] = [:]
    /// Tabs closed while their download goes on, until it ends and reports.
    @ObservationIgnored private var finishingDownloads: [UUID: BrowserTab] = [:]
    /// Open terminal tabs' shells, by pane.
    private(set) var terminals: [UUID: TerminalTab] = [:]
    /// Open diagram tabs' Mermaid sources, by pane.
    private(set) var diagrams: [UUID: String] = [:]
    /// The galleries image tabs opened from the transcript step through, by
    /// pane. A restored image tab has none and shows the one image it names.
    private(set) var imageGalleries: [WorkspacePane: ImageGallery] = [:]
    /// Open Markdown file tabs showing their source; the rest show rendered.
    private(set) var markdownSources: Set<WorkspacePane> = []
    /// Lines file tabs are to show, until their views show them.
    private(set) var lineReveals: [WorkspacePane: FileLineReveal] = [:]
    /// File tabs' find bars, made as they're first asked for. Each is
    /// observed itself; making one doesn't re-render the workspace.
    @ObservationIgnored private var finds: [WorkspacePane: FileFind] = [:]
    @ObservationIgnored private var taskFinds: [WorkspacePane: TaskTerminalSearchController] = [:]
    /// Makes the engine behind each browser tab.
    @ObservationIgnored var makeBrowserEngine: @MainActor () -> any BrowserEngine = WebKitBrowserEngine.make
    /// Where browser downloads and terminal notifications are reported.
    @ObservationIgnored weak var feedback: SessionFeedback?
    /// Whether Kit is the active app, so a notification from a terminal the
    /// user is looking at needs no toast.
    @ObservationIgnored var appIsActive: @MainActor () -> Bool = { NSApp?.isActive ?? false }
    /// The session's working directory, which decides whether a linked path
    /// opens as a workspace file or a host file.
    @ObservationIgnored var currentDirectory: @MainActor () -> String? = { nil }
    /// Whether the session's server runs on this Mac, whose files and apps
    /// some file actions use.
    @ObservationIgnored var thisMac: @MainActor () -> ThisMacGate = { .unverified }
    /// What reveals and opens this Mac's files in other programs.
    @ObservationIgnored var localFiles = LocalFileOpener()
    /// The absolute path the session's server reports for a "~" or "~/"
    /// path, or nil when it can't. A server file opened by such a path opens
    /// by that one, so it shares the tab its absolute path and its comments
    /// open (ADR 0087).
    @ObservationIgnored var locateHostPath: (@MainActor (String) async -> String?)?
    /// Counts the panes asked to open, so a path found after a later request
    /// to open a pane opens nothing.
    @ObservationIgnored private var openings = 0

    struct TabDrag: Equatable {
        var pane: WorkspacePane
        /// Pointer location in the workspace's coordinate space.
        var location: CGPoint
        /// Where the tab would land; nil where a drop does nothing.
        var target: TileDropTarget?
    }

    var selected: WorkspacePane { tiles[focusedTile]?.selected ?? .conversation }
    /// Tiles on screen: the zoomed tile, or every leaf.
    var visibleTiles: [UUID] { zoomedTile.map { [$0] } ?? root.tiles }

    func tile(containing pane: WorkspacePane) -> UUID? {
        root.tiles.first { tiles[$0]?.panes.contains(pane) == true }
    }

    /// Whether the pane is the selected tab of a tile on screen.
    func isVisible(_ pane: WorkspacePane) -> Bool {
        guard let tile = tile(containing: pane) else { return false }
        return tiles[tile]?.selected == pane && visibleTiles.contains(tile)
    }

    /// The panes whose views are built, in `panes` order: those on screen,
    /// those that have been, and those always built. A pane hidden since it
    /// opened, such as a restored background tab, is built when first shown,
    /// and stays built while it is open so showing it again keeps its state.
    func builtPanes() -> [WorkspacePane] {
        for pane in panes where isVisible(pane) { shownPanes.insert(pane) }
        shownPanes.formIntersection(panes)
        return panes.filter { !$0.buildsWhenShown || shownPanes.contains($0) }
    }

    func focus(tile: UUID) {
        guard tiles[tile] != nil else { return }
        focusedTile = tile
    }

    /// Selects an open pane and focuses its tile, ending a zoom that hides it.
    func select(_ pane: WorkspacePane) {
        guard let tile = tile(containing: pane) else { return }
        tiles[tile]?.selected = pane
        terminal(pane)?.bell = false
        if let zoomedTile, zoomedTile != tile { self.zoomedTile = nil }
        focus(tile: tile)
    }

    /// Brings an open pane to the front of its tile, ending a zoom that hides
    /// it, without moving focus to its tile, as when the agent acts on it.
    func reveal(_ pane: WorkspacePane) {
        guard let tile = tile(containing: pane) else { return }
        tiles[tile]?.selected = pane
        if let zoomedTile, zoomedTile != tile { self.zoomedTile = nil }
    }

    /// Opens a pane as a tab in the focused tile, or selects it if it is open.
    /// A server file named by a "~/" path opens once the server reports its
    /// absolute path; `lines` are revealed in the file then.
    func open(_ pane: WorkspacePane, revealing lines: FileLineRange? = nil) {
        let place: @MainActor (WorkspacePane) -> Void = { pane in
            self.openHere(pane)
            if let lines { self.reveal(lines, in: pane) }
        }
        if locates(pane, then: place) { return }
        place(pane)
    }

    private func openHere(_ pane: WorkspacePane) {
        if case .browser(let id) = pane, browsers[id] == nil { return }
        if case .terminal(let id) = pane, terminals[id] == nil { return }
        if case .diagram(let id) = pane, diagrams[id] == nil { return }
        if !panes.contains(pane) {
            panes.append(pane)
            tiles[focusedTile]?.panes.append(pane)
            zoomedTile = nil
        }
        select(pane)
    }

    /// Opens a pane beside `anchor`'s tile: in the neighbouring tile, preferring
    /// the one to its right, or in a new tile on its right when it has none.
    /// A pane that is already open is selected where it is. A server file
    /// named by a "~/" path opens once the server reports its absolute path;
    /// `lines` are revealed in the file then.
    func open(_ pane: WorkspacePane, beside anchor: WorkspacePane, revealing lines: FileLineRange? = nil) {
        let place: @MainActor (WorkspacePane) -> Void = { pane in
            self.openHere(pane, beside: anchor)
            if let lines { self.reveal(lines, in: pane) }
        }
        if locates(pane, then: place) { return }
        place(pane)
    }

    /// Opens the server file `pane` names by a "~" or "~/" path, by the
    /// absolute path the server reports or else as named, with `open`, in
    /// the background; a later request to open a pane abandons it. Returns
    /// false, doing nothing, for any other pane or when nothing can report
    /// the path.
    private func locates(_ pane: WorkspacePane, then open: @escaping @MainActor (WorkspacePane) -> Void) -> Bool {
        openings += 1
        guard case .hostFile(let path) = pane, path == "~" || path.hasPrefix("~/"), let locate = locateHostPath else {
            return false
        }
        let opening = openings, cwd = currentDirectory()
        Task { @MainActor [weak self] in
            let located = await locate(path)
            guard let self, self.openings == opening else { return }
            open(located.flatMap { FilePaths.serverPane(for: $0, cwd: cwd) } ?? pane)
        }
        return true
    }

    private func openHere(_ pane: WorkspacePane, beside anchor: WorkspacePane) {
        if case .browser(let id) = pane, browsers[id] == nil { return }
        if case .terminal(let id) = pane, terminals[id] == nil { return }
        if case .diagram(let id) = pane, diagrams[id] == nil { return }
        guard !panes.contains(pane) else { select(pane); return }
        guard let home = tile(containing: anchor) else { openHere(pane); return }
        let neighbor = [TileDirection.right, .down, .left, .up].lazy
            .compactMap { self.root.neighbor(of: home, $0, in: self.bounds) }.first
            ?? root.tiles.first { $0 != home }
        panes.append(pane)
        zoomedTile = nil
        if let neighbor {
            tiles[neighbor]?.panes.append(pane)
            select(pane)
        } else {
            tiles[home]?.panes.append(pane)
            move(pane, to: home, edge: .right)
        }
    }

    /// Adds a pane as the last tab of `anchor`'s tile without selecting it,
    /// moving focus, or ending a zoom, as when a subagent starts. A pane that
    /// is already open stays as it is.
    func openInBackground(_ pane: WorkspacePane, inTileOf anchor: WorkspacePane) {
        if case .browser(let id) = pane, browsers[id] == nil { return }
        if case .terminal(let id) = pane, terminals[id] == nil { return }
        if case .diagram(let id) = pane, diagrams[id] == nil { return }
        guard !panes.contains(pane), let home = tile(containing: anchor) else { return }
        panes.append(pane)
        tiles[home]?.panes.append(pane)
    }

    /// Opens a file the diff shows, by its workspace path, in its tab beside
    /// the Diff pane, keeping the diff in view; an open tab is selected
    /// where it is.
    func openChangedFile(_ path: String) {
        open(.file(path), beside: .review)
    }

    /// Closes a pane. A tile left without tabs is removed, and its sibling
    /// takes its place. A browser tab closed `keepingDownload` stays alive,
    /// out of view, until its download finishes or fails.
    func close(_ pane: WorkspacePane, keepingDownload: Bool = false) {
        guard pane.closable, let id = tile(containing: pane), var tile = tiles[id],
              let index = tile.panes.firstIndex(of: pane) else { return }
        if case .file(let path) = pane { filePreviews.remove(path) }
        if case .browser(let id) = pane {
            let tab = browsers.removeValue(forKey: id)
            if keepingDownload, let tab { finishingDownloads[id] = tab } else { tab?.close() }
        }
        if case .terminal(let id) = pane { terminals.removeValue(forKey: id)?.close() }
        if case .diagram(let id) = pane { diagrams.removeValue(forKey: id) }
        if case .image = pane { imageGalleries.removeValue(forKey: pane) }
        markdownSources.remove(pane)
        lineReveals.removeValue(forKey: pane)
        finds.removeValue(forKey: pane)
        taskFinds.removeValue(forKey: pane)
        panes.removeAll { $0 == pane }
        tile.panes.remove(at: index)
        if tile.panes.isEmpty {
            removeTile(id)
        } else {
            if tile.selected == pane { tile.selected = tile.panes[min(index, tile.panes.count - 1)] }
            tiles[id] = tile
        }
    }

    /// Moves a pane into `target`'s tab group, or onto one of its edges as a
    /// new tile. The source tile is removed if the move empties it.
    func move(_ pane: WorkspacePane, to target: UUID, edge: TileDropEdge) {
        move(pane, to: TileDropTarget(tile: target, edge: edge))
    }

    /// Moves a pane to a drop target. A strip drop with an index inserts the
    /// tab at that gap, which reorders it within its own tile.
    func move(_ pane: WorkspacePane, to drop: TileDropTarget) {
        guard canMove(pane, to: drop), let source = tile(containing: pane), var from = tiles[source],
              let index = from.panes.firstIndex(of: pane) else { return }
        let target = drop.tile, edge = drop.edge
        from.panes.remove(at: index)
        if from.selected == pane, !from.panes.isEmpty { from.selected = from.panes[min(index, from.panes.count - 1)] }
        tiles[source] = from
        if from.panes.isEmpty { removeTile(source) }
        if edge == .center {
            // Gaps count the moved tab while it was still in its own strip.
            let gap = source == target && (drop.index ?? 0) > index ? drop.index! - 1 : drop.index
            let count = tiles[target]?.panes.count ?? 0
            tiles[target]?.panes.insert(pane, at: min(max(gap ?? count, 0), count))
            tiles[target]?.selected = pane
            focus(tile: target)
        } else {
            let id = UUID()
            tiles[id] = WorkspaceTile(panes: [pane], selected: pane)
            root = root.inserting(id, beside: target, on: edge)
            focus(tile: id)
        }
        zoomedTile = nil
    }

    /// Whether moving `pane` to `target` would change anything. A tab can't
    /// join its own tile, and a tile's only tab can't split away from it.
    func canMove(_ pane: WorkspacePane, to target: TileDropTarget) -> Bool {
        guard let source = tile(containing: pane), let from = tiles[source], tiles[target.tile] != nil,
              let position = from.panes.firstIndex(of: pane) else { return false }
        guard source == target.tile else { return true }
        if target.edge != .center { return from.panes.count > 1 }
        // Within its own strip, a tab moves only if it lands in another gap.
        guard let index = target.index else { return false }
        return index != position && index != position + 1
    }

    /// Moves a pane into a new tile beside its own, on `edge`.
    func split(_ pane: WorkspacePane, _ edge: TileDropEdge) {
        guard let tile = tile(containing: pane) else { return }
        move(pane, to: tile, edge: edge)
    }

    /// Whether `split` would move anything: the pane's tile has other tabs.
    func canSplit(_ pane: WorkspacePane) -> Bool {
        tile(containing: pane).flatMap { tiles[$0] }.map { $0.panes.count > 1 } ?? false
    }

    /// Gathers every pane into one tile, Agent first, selecting `pane`.
    func joinTiles(selecting pane: WorkspacePane) {
        let id = UUID()
        let ordered = [WorkspacePane.conversation] + root.tiles.flatMap { tiles[$0]?.panes ?? [] }.filter { $0 != .conversation }
        tiles = [id: WorkspaceTile(panes: ordered, selected: ordered.contains(pane) ? pane : .conversation)]
        root = .tile(id)
        zoomedTile = nil
        focus(tile: id)
    }

    func toggleZoom() {
        zoomedTile = zoomedTile == nil && root.tiles.count > 1 ? focusedTile : nil
        focus(tile: focusedTile)
    }

    func equalize() { root = root.equalized() }

    /// Evens out one split and the splits nested in it.
    func equalize(split id: UUID) {
        guard let split = root.split(id) else { return }
        let even = TileTree.split(split).equalized()
        root = root.replacingSplit(id, with: even)
    }

    func setRatio(_ ratio: Double, for split: UUID) { root = root.settingRatio(split, to: ratio) }

    // MARK: Restoration

    /// The layout as restoration intent.
    var arrangement: TileArrangement {
        func node(_ tree: TileTree) -> TileArrangement.Node {
            switch tree {
            case .tile(let id):
                let tile = tiles[id] ?? WorkspaceTile(panes: [], selected: .conversation)
                return .tile(.init(panes: tile.panes.map(\.id), selected: tile.selected.id))
            case .split(let split):
                return .split(.init(axis: split.axis == .horizontal ? .horizontal : .vertical,
                                    ratio: split.ratio, first: node(split.first), second: node(split.second)))
            }
        }
        // Each browser tab's address, by pane, read in pane order so the
        // arrangement tracks address changes.
        var addresses: [String: String] = [:]
        for pane in panes {
            if case .browser(let id) = pane, let url = browsers[id]?.url {
                addresses[pane.id] = BrowserAddress.withoutCredentials(url).absoluteString
            }
        }
        // Each terminal's working directory, so relaunch starts a shell there.
        var directories: [String: String] = [:]
        for pane in panes {
            if case .terminal(let id) = pane, let tab = terminals[id] { directories[pane.id] = tab.directory }
        }
        // Markdown tabs showing their source, in pane order.
        let sources = panes.filter { markdownSources.contains($0) }.map(\.id)
        return TileArrangement(root: node(root), focused: root.tiles.firstIndex(of: focusedTile) ?? 0,
                               zoomed: zoomedTile != nil, browsers: addresses.isEmpty ? nil : addresses,
                               terminals: directories.isEmpty ? nil : directories,
                               markdownSources: sources.isEmpty ? nil : sources)
    }

    /// Replaces the layout with a saved one. Unknown and repeated panes are
    /// dropped, tiles left without tabs collapse into their siblings, and the
    /// Agent tab is kept, in the first tile if the layout lost it.
    func restore(_ arrangement: TileArrangement) {
        var seen = Set<WorkspacePane>()
        var restored: [UUID: WorkspaceTile] = [:]
        func build(_ node: TileArrangement.Node, depth: Int) -> TileTree? {
            switch node {
            case .tile(let saved):
                guard restored.count < TileArrangement.maximumTiles else { return nil }
                let panes = saved.panes.compactMap(WorkspacePane.init(id:)).filter { pane in
                    seen.count < TileArrangement.maximumPanes && seen.insert(pane).inserted
                }
                guard let first = panes.first else { return nil }
                let id = UUID()
                let selected = WorkspacePane(id: saved.selected).flatMap { panes.contains($0) ? $0 : nil } ?? first
                restored[id] = WorkspaceTile(panes: panes, selected: selected)
                return .tile(id)
            case .split(let split):
                guard depth < TileArrangement.maximumDepth else { return nil }
                let first = build(split.first, depth: depth + 1)
                let second = build(split.second, depth: depth + 1)
                // Unwrap each side on its own: older compilers flag the
                // autoclosure in `first ?? second` as a data race.
                guard let first else { return second }
                guard let second else { return first }
                let ratio = split.ratio.isFinite ? split.ratio : 0.5
                return .split(.init(id: UUID(), axis: split.axis == .horizontal ? .horizontal : .vertical,
                                    ratio: min(max(ratio, TileTree.ratioRange.lowerBound), TileTree.ratioRange.upperBound),
                                    first: first, second: second))
            }
        }
        guard let tree = build(arrangement.root, depth: 0), let leading = tree.tiles.first else { return }
        if !seen.contains(.conversation) { restored[leading]?.panes.insert(.conversation, at: 0) }
        root = tree
        tiles = restored
        panes = tree.tiles.flatMap { restored[$0]?.panes ?? [] }
        for tab in browsers.values { tab.close() }
        browsers = [:]
        for pane in panes {
            guard case .browser(let id) = pane else { continue }
            // A saved address that isn't a web address or local file restores a blank tab.
            let url = arrangement.browsers?[pane.id].flatMap(URL.init(string:)).flatMap { BrowserAddress.isBrowsable($0) ? $0 : nil }
            adopt(BrowserTab(id: id, url: url, makeEngine: makeBrowserEngine))
        }
        for tab in terminals.values { tab.close() }
        terminals = [:]
        diagrams = [:]
        imageGalleries = [:]
        for pane in panes {
            guard case .terminal(let id) = pane else { continue }
            // A terminal starts a new shell in its last directory, or in the
            // home directory when that wasn't saved.
            adopt(TerminalTab(id: id, directory: arrangement.terminals?[pane.id] ?? ""))
        }
        let sources = Set(arrangement.markdownSources ?? [])
        markdownSources = Set(panes.filter { $0.isMarkdown && sources.contains($0.id) })
        lineReveals = [:]
        finds = [:]
        taskFinds = [:]
        let order = tree.tiles
        focusedTile = order[min(max(arrangement.focused, 0), order.count - 1)]
        zoomedTile = arrangement.zoomed && order.count > 1 ? focusedTile : nil
    }

    // MARK: Keyboard commands

    /// Focuses the nearest tile in `direction`, ending a zoom.
    func focus(_ direction: TileDirection) {
        guard let neighbor = root.neighbor(of: focusedTile, direction, in: bounds) else { return }
        zoomedTile = nil
        focus(tile: neighbor)
    }

    func canFocus(_ direction: TileDirection) -> Bool {
        root.neighbor(of: focusedTile, direction, in: bounds) != nil
    }

    /// Tiles never shrink below this from the keyboard, matching divider drags.
    static let minimumTileSize = CGSize(width: 160, height: 120)
    static let resizeStep: CGFloat = 40

    /// Moves the focused tile's nearest divider on `direction`'s axis one step
    /// toward `direction`. A step that would shrink a tile below the minimum
    /// size is refused.
    func resize(_ direction: TileDirection) {
        guard zoomedTile == nil else { return }
        let resized = root.resizing(focusedTile, direction, by: Self.resizeStep, in: bounds, gap: tileGap)
        guard resized != root else { return }
        let before = root.layout(in: bounds, gap: tileGap).tiles
        let after = resized.layout(in: bounds, gap: tileGap).tiles
        // A tile already below the minimum, as in a small window, may still grow.
        let fits = after.allSatisfy { id, frame in
            let old = before[id] ?? frame
            return (frame.width >= Self.minimumTileSize.width || frame.width >= old.width)
                && (frame.height >= Self.minimumTileSize.height || frame.height >= old.height)
        }
        if fits { root = resized }
    }

    /// Moves the focused tile's selected tab into the neighboring tile in
    /// `direction`. At the workspace's edge, the tab splits into a new tile on
    /// that side instead, if its tile has others.
    func moveSelectedTab(_ direction: TileDirection) {
        guard let target = moveTarget(direction) else { return }
        move(selected, to: target)
    }

    func canMoveSelectedTab(_ direction: TileDirection) -> Bool { moveTarget(direction) != nil }

    private func moveTarget(_ direction: TileDirection) -> TileDropTarget? {
        let target: TileDropTarget
        if let neighbor = root.neighbor(of: focusedTile, direction, in: bounds) {
            target = TileDropTarget(tile: neighbor, edge: .center)
        } else {
            let edge: TileDropEdge = switch direction {
            case .left: .left
            case .right: .right
            case .up: .top
            case .down: .bottom
            }
            target = TileDropTarget(tile: focusedTile, edge: edge)
        }
        return canMove(selected, to: target) ? target : nil
    }

    /// Selects the tab `offset` places from the focused tile's selected tab,
    /// wrapping around.
    func selectAdjacentTab(_ offset: Int) {
        guard let tile = tiles[focusedTile], tile.panes.count > 1,
              let index = tile.panes.firstIndex(of: tile.selected) else { return }
        let count = tile.panes.count
        select(tile.panes[((index + offset) % count + count) % count])
    }

    func canSelectAdjacentTab() -> Bool { (tiles[focusedTile]?.panes.count ?? 0) > 1 }

    /// Ends a tab drag without dropping it.
    func cancelTabDrag() {
        guard let drag = tabDrag else { return }
        cancelledDrag = drag.pane
        tabDrag = nil
    }

    /// Whether the drag of `pane` was cancelled. Ending the gesture clears it.
    func dragCancelled(_ pane: WorkspacePane, ending: Bool = false) -> Bool {
        guard cancelledDrag == pane else { return false }
        if ending { cancelledDrag = nil }
        return true
    }

    // MARK: Line links

    /// Has an open file tab show `lines`: scrolled to and highlighted. A
    /// later request replaces one its view hasn't shown yet.
    func reveal(_ lines: FileLineRange, in pane: WorkspacePane) {
        guard panes.contains(pane) else { return }
        lineReveals[pane] = FileLineReveal(lines: lines)
    }

    /// The lines a file tab is to show, until its view shows them.
    func lineReveal(for pane: WorkspacePane) -> FileLineReveal? { lineReveals[pane] }

    /// Notes that a file tab's view has shown `reveal`.
    func finishLineReveal(_ reveal: FileLineReveal, in pane: WorkspacePane) {
        if lineReveals[pane] == reveal { lineReveals.removeValue(forKey: pane) }
    }

    // MARK: Find

    /// A file tab's find bar; nil for other tabs.
    func find(for pane: WorkspacePane) -> FileFind? {
        guard pane.isFile else { return nil }
        if let find = finds[pane] { return find }
        let find = FileFind()
        finds[pane] = find
        return find
    }

    /// A background task log tab's find bar; nil for other tabs.
    func taskFind(for pane: WorkspacePane) -> TaskTerminalSearchController? {
        guard case .task = pane else { return nil }
        if let find = taskFinds[pane] { return find }
        let find = TaskTerminalSearchController()
        taskFinds[pane] = find
        return find
    }

    // MARK: Markdown files

    /// Whether a Markdown file tab shows its source rather than rendered.
    func showsMarkdownSource(_ pane: WorkspacePane) -> Bool {
        markdownSources.contains(pane)
    }

    /// Shows an open Markdown file tab as source or rendered.
    func showMarkdownSource(_ pane: WorkspacePane, _ source: Bool = true) {
        guard pane.isMarkdown, panes.contains(pane) else { return }
        if source { markdownSources.insert(pane) } else { markdownSources.remove(pane) }
    }

    func toggleMarkdownSource(_ pane: WorkspacePane) {
        showMarkdownSource(pane, !showsMarkdownSource(pane))
    }

    // MARK: Browser tabs

    /// The name a pane's tab shows.
    func title(of pane: WorkspacePane) -> String {
        if case .browser(let id) = pane, let tab = browsers[id] { return tab.title }
        if case .terminal(let id) = pane, let tab = terminals[id] { return tab.title }
        if case .image = pane, let gallery = imageGalleries[pane] { return gallery.current.filename }
        return pane.title
    }

    func browser(_ pane: WorkspacePane) -> BrowserTab? {
        guard case .browser(let id) = pane else { return nil }
        return browsers[id]
    }

    /// Opens a browser tab at `url`, or a blank one with its address field
    /// focused. It opens in `tile`, beside `anchor`'s tile, or in the
    /// focused tile.
    @discardableResult
    func openBrowser(_ url: URL? = nil, in tile: UUID? = nil, beside anchor: WorkspacePane? = nil) -> BrowserTab {
        let tab = BrowserTab(makeEngine: makeBrowserEngine)
        adopt(tab)
        let pane = WorkspacePane.browser(tab.id)
        if let anchor {
            open(pane, beside: anchor)
        } else {
            if let tile { focus(tile: tile) }
            open(pane)
        }
        if let url { tab.load(url) } else { tab.requestAddressFocus() }
        return tab
    }

    /// Opens a page the session asked for as a new tab in the tile holding
    /// the most recently opened browser tab, so requested pages gather in one
    /// place. A tile that also holds `anchor` is not used, so the page never
    /// hides it; without another browser tile the page opens beside `anchor`.
    @discardableResult
    func openRequestedPage(_ url: URL, beside anchor: WorkspacePane) -> BrowserTab {
        let home = tile(containing: anchor)
        let target = panes.reversed().lazy.compactMap { pane -> UUID? in
            guard case .browser = pane, let tile = self.tile(containing: pane), tile != home else { return nil }
            return tile
        }.first
        let tab = target.map { openBrowser(url, in: $0) } ?? openBrowser(url, beside: anchor)
        tab.opener = .agent
        return tab
    }

    /// Opens a web link in a browser tab beside `anchor`, and a file link in
    /// its tab. A `file://` link opens in a browser tab too when the
    /// session's server is on this Mac, where the file is; otherwise it
    /// opens the server's file, as a path does. Returns false, opening
    /// nothing, for a link that isn't a web address or that the user asked
    /// to open externally; the caller hands those to the system. A file the
    /// user asked to open externally opens in its default app when it's on
    /// this Mac.
    @discardableResult
    func openLink(_ url: URL, beside anchor: WorkspacePane, externally: Bool = false) -> Bool {
        if BrowserAddress.isLocalFile(url), !externally, thisMac() == .available {
            openBrowser(url, beside: anchor)
            return true
        }
        if let path = FilePaths.path(fromLink: url) {
            // A transcript path names a file on the server.
            guard let pane = FilePaths.serverPane(for: path, cwd: currentDirectory()) else { return true }
            openFile(pane, externally: externally) {
                self.open(pane, beside: anchor, revealing: FilePaths.lines(fromLink: url))
            }
            return true
        }
        guard BrowserAddress.isWeb(url), !externally else { return false }
        openBrowser(url, beside: anchor)
        return true
    }

    /// Whether the file `pane` shows is on this Mac: a file of this Mac's,
    /// or the session's when its server is here.
    func isOnThisMac(_ pane: WorkspacePane) -> Bool {
        if case .localFile = pane { return true }
        return thisMac() == .available
    }

    /// A file pane's path and what reveals and opens it here, as its tab's
    /// menu offers; nil for a pane that isn't a file.
    func fileActions(for pane: WorkspacePane) -> FileTabActions? {
        var actions: FileTabActions
        switch pane {
        case .file(let file): actions = FileTabActions(file: file, cwd: currentDirectory(), gate: thisMac())
        case .hostFile(let file): actions = FileTabActions(file: file, cwd: nil, gate: thisMac())
        case .localFile(let file): actions = FileTabActions(file: file, cwd: nil, gate: .available)
        default: return nil
        }
        actions.opener = localFiles
        return actions
    }

    /// Opens the file `pane` shows in its default app when `externally` asks
    /// and it's on this Mac; otherwise as `inKit` opens it.
    func openFile(_ pane: WorkspacePane, externally: Bool, inKit: () -> Void) {
        if externally, let actions = fileActions(for: pane), actions.localReason == nil {
            actions.openInDefaultApp()
        } else {
            inKit()
        }
    }

    /// The file a transcript link names, as `openLink` opens it, and what
    /// reveals and opens it here.
    func fileActions(forLink url: URL) -> FileTabActions? {
        guard let path = FilePaths.path(fromLink: url),
              let pane = FilePaths.serverPane(for: path, cwd: currentDirectory()) else { return nil }
        return fileActions(for: pane)
    }

    /// Opens an authorization page in a browser tab beside `anchor` whose
    /// redirect goes to `receive` instead of loading. A tab already waiting
    /// for the same redirect, or still showing the page, as after a
    /// relaunch, is shown instead of opening another.
    @discardableResult
    func openAuthorization(_ url: URL, redirect: AuthorizationRedirect, beside anchor: WorkspacePane,
                           receive: @escaping @MainActor (URL) -> Bool) -> BrowserTab {
        let receiver = BrowserRedirectReceiver(redirect: redirect, receive: receive)
        let tabs = panes.compactMap(browser)
        if let waiting = tabs.first(where: { $0.redirectReceiver?.redirect == redirect })
            ?? tabs.first(where: { $0.redirectReceiver == nil && $0.url == url }) {
            if waiting.redirectReceiver == nil { waiting.redirectReceiver = receiver }
            open(.browser(waiting.id), beside: anchor)
            return waiting
        }
        let tab = openBrowser(url, beside: anchor)
        tab.redirectReceiver = receiver
        return tab
    }

    /// Closes the page waiting for a redirect another browser received.
    func closeAuthorization(_ redirect: AuthorizationRedirect) {
        for pane in panes where browser(pane)?.redirectReceiver?.redirect == redirect { close(pane) }
    }

    /// Stops every page and ends every shell when the session tab closes.
    func closeLiveTabs() {
        for tab in browsers.values { tab.close() }
        for tab in finishingDownloads.values { tab.close() }
        finishingDownloads = [:]
        for tab in terminals.values { tab.close() }
    }

    // MARK: Diagram tabs

    /// The Mermaid source a diagram tab shows.
    func diagram(_ pane: WorkspacePane) -> String? {
        guard case .diagram(let id) = pane else { return nil }
        return diagrams[id]
    }

    /// Opens a Mermaid diagram in a tab beside `anchor`'s tile, or selects
    /// the tab already showing the same source.
    func openDiagram(_ source: String, beside anchor: WorkspacePane) {
        let open = panes.first { if case .diagram(let id) = $0 { diagrams[id] == source } else { false } }
        if let open { select(open); return }
        let id = UUID()
        diagrams[id] = source
        self.open(.diagram(id), beside: anchor)
    }

    // MARK: Image tabs

    /// The gallery an image tab steps through, when it was opened from one.
    func imageGallery(_ pane: WorkspacePane) -> ImageGallery? { imageGalleries[pane] }

    /// Opens a gallery in an image tab beside `anchor`'s tile, showing its
    /// current image. A gallery has one tab: a tab already open for the same
    /// images shows this one instead. A new gallery's tab is named by the
    /// first of its images not already naming another gallery's tab, so a
    /// gallery that shares an image with an open one doesn't take it over.
    /// A restored tab showing one of its images becomes its tab. Only when
    /// every one of its images names another gallery's tab does it replace
    /// the gallery in its first image's tab: a tab's identity is an
    /// attachment, which it shows again when restored.
    func openImages(_ gallery: ImageGallery, beside anchor: WorkspacePane) {
        let candidates = gallery.images.map { WorkspacePane.image(id: $0.id, filename: $0.filename) }
        let ids = gallery.images.map(\.id)
        if let pane = candidates.first(where: { imageGalleries[$0]?.images.map(\.id) == ids }),
           let open = imageGalleries[pane] {
            open.present(gallery.index)
            self.open(pane, beside: anchor)
            return
        }
        let pane = candidates.first { imageGalleries[$0] == nil } ?? candidates[0]
        imageGalleries[pane] = gallery
        open(pane, beside: anchor)
    }

    // MARK: Terminal tabs

    func terminal(_ pane: WorkspacePane) -> TerminalTab? {
        guard case .terminal(let id) = pane else { return nil }
        return terminals[id]
    }

    /// Terminals whose commands are still running, which closing would end.
    var busyTerminals: [TerminalTab] {
        panes.compactMap { terminal($0) }.filter(\.needsConfirmClose)
    }

    /// Opens a terminal in `tile`, or in the focused tile, starting in
    /// `directory`: the session's working directory. `initialInput` is typed
    /// into its shell, such as a command to run.
    @discardableResult
    func openTerminal(in tile: UUID? = nil, directory: String, initialInput: String? = nil) -> TerminalTab {
        let tab = TerminalTab(directory: directory, initialInput: initialInput)
        adopt(tab)
        if let tile { focus(tile: tile) }
        open(.terminal(tab.id))
        return tab
    }

    private func adopt(_ tab: TerminalTab) {
        terminals[tab.id] = tab
        tab.onRequest = { [weak self, weak tab] request in
            guard let self, let tab else { return }
            self.handle(request, from: tab)
        }
    }

    private func handle(_ request: TerminalTabRequest, from tab: TerminalTab) {
        let pane = WorkspacePane.terminal(tab.id)
        switch request {
        case .close:
            close(pane)
        case .bell:
            // Only a terminal that isn't on screen keeps a mark.
            if !isVisible(pane) { tab.bell = true }
        case .notification(let title, let body):
            // A terminal on screen in the active app shows its own output.
            if isVisible(pane) && appIsActive() { return }
            if !isVisible(pane) { tab.bell = true }
            let heading = title.isEmpty ? body : title
            let detail = (title.isEmpty ? [] : [body]) + [tab.title]
            feedback?.show(title: heading.isEmpty ? "Terminal" : heading,
                           detail: detail.filter { !$0.isEmpty }.joined(separator: " · "),
                           icon: .terminalWindow, actionTitle: "Show") { [weak self] in
                self?.select(pane)
            }
        case .openURL(let url):
            // A terminal's file links open in their default apps.
            if BrowserAddress.isLocalFile(url) || !openLink(url, beside: pane) { NSWorkspace.shared.open(url) }
        }
    }

    private func adopt(_ tab: BrowserTab) {
        browsers[tab.id] = tab
        tab.onRequest = { [weak self, weak tab] request in
            guard let self, let tab else { return }
            self.handle(request, from: tab)
        }
    }

    private func handle(_ request: BrowserTabRequest, from tab: BrowserTab) {
        let pane = WorkspacePane.browser(tab.id)
        switch request {
        case .openTab(let child):
            // A page's new window opens as the next tab in the same tile.
            guard insert(child, after: tab) else { child.close(); return }
            select(.browser(child.id))
        case .openLink(let url, let referrer, let select):
            let child = BrowserTab(makeEngine: makeBrowserEngine)
            guard insert(child, after: tab) else { return }
            child.load(url, referrer: referrer)
            if select { self.select(.browser(child.id)) } else { child.sizeUnshownPage() }
        case .close:
            close(pane)
        case .closeKeepingDownload:
            // The person returns to the tab that opened it, if it was in front.
            let opener = tab.openedFrom.map(WorkspacePane.browser)
            let home = tile(containing: pane)
            let returns = home.map { tiles[$0]?.selected == pane } == true
                && opener.map { self.tile(containing: $0) == home } == true
            close(pane, keepingDownload: true)
            if returns, let opener, let home {
                tiles[home]?.selected = opener
            }
        case .downloadFinished(let file, let source):
            feedback?.show(title: "Downloaded " + file.lastPathComponent,
                           detail: "Saved to Downloads" + (source.map { " from " + BrowserAddress.hostLabel($0) } ?? ""),
                           icon: .arrowDown, actionTitle: "Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            }
        case .downloadFailed(let filename, let message):
            feedback?.show(title: "Couldn’t download " + filename, detail: message, tone: .error, persistent: true)
        }
        switch request {
        case .downloadFinished, .downloadFailed:
            // A tab kept only for its download ends with it.
            finishingDownloads.removeValue(forKey: tab.id)?.close()
        default: break
        }
    }

    /// Adds `child`, a tab `opener` opened, to `opener`'s tile after it and
    /// the tabs it, or tabs it opened, opened before that still follow it,
    /// as in Safari: tabs opened from one page stay in the order they were
    /// opened. Returns false, adding nothing, when `opener` is no longer in
    /// a tile.
    private func insert(_ child: BrowserTab, after opener: BrowserTab) -> Bool {
        let pane = WorkspacePane.browser(opener.id)
        guard let id = tile(containing: pane), let strip = tiles[id]?.panes,
              var index = strip.firstIndex(of: pane).map({ $0 + 1 }) else { return false }
        while index < strip.count, opened(strip[index], from: opener.id) { index += 1 }
        child.openedFrom = opener.id
        adopt(child)
        let opened = WorkspacePane.browser(child.id)
        panes.append(opened)
        tiles[id]?.panes.insert(opened, at: index)
        return true
    }

    /// Whether `pane` is a browser tab that the tab `opener` opened, or
    /// that a tab it opened did, and so on.
    private func opened(_ pane: WorkspacePane, from opener: UUID) -> Bool {
        var seen: Set<UUID> = []
        var next = browser(pane)?.openedFrom
        while let id = next, seen.insert(id).inserted {
            if id == opener { return true }
            next = browsers[id]?.openedFrom
        }
        return false
    }

    private func removeTile(_ id: UUID) {
        guard let remaining = root.removing(id) else { return }
        root = remaining
        tiles[id] = nil
        if zoomedTile == id { zoomedTile = nil }
        if focusedTile == id, let first = remaining.tiles.first { focusedTile = first }
    }

    var scratchpadState: ScratchpadState
    var scratchpadPosition = SourceEditorState()
    var scratchpad: String {
        get { scratchpadState.draft }
        set { scratchpadState.edit(newValue) }
    }
    var selectedFile = ""
    var changesVisible = true
    var notes: [String: String] = [:]
    /// Browser element annotations waiting in the composer.
    let browserAnnotations = BrowserAnnotationDraft()
    let diagramAnnotations = DiagramAnnotationDraft()
    /// Comments on selected text waiting in the composer (ADR 0070).
    let textComments = TextCommentDraft()
    var editingLine: Int?
    var noteDraft = ""

    init(demo: Bool = true, diffPreferences: DiffPreferences = .shared) {
        diff = DiffState(preferences: diffPreferences)
        let tile = UUID()
        root = .tile(tile)
        tiles = [tile: WorkspaceTile(panes: [.conversation], selected: .conversation)]
        focusedTile = tile
        fixture = WorkspaceFixture(files: [], scratchpad: demo ? "# Scratchpad\n\n" : "")
        scratchpadState = ScratchpadState(demo: demo)
        selectedFile = fixture.files.first(where: { !$0.patch.isEmpty })?.path ?? ""
    }

    func closeScratchpad(client: any ScratchpadClient, session: String) async {
        if scratchpadState.dirty {
            guard await scratchpadState.save(client: client, session: session) else { select(.scratchpad); return }
        }
        close(.scratchpad)
    }

    func invalidateDirectory() {
        fileIndex = FileIndexCache()
        filePreviews.clear()
        diff.invalidate()
        for pane in panes { if case .file = pane { close(pane) } }
        selectedFile = ""
        editingLine = nil
    }

    func noteKey(_ line: Int) -> String { "\(selectedFile):\(line)" }

    func saveNote() {
        guard let line = editingLine else { return }
        let value = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { notes.removeValue(forKey: noteKey(line)) }
        else { notes[noteKey(line)] = value }
        editingLine = nil
        noteDraft = ""
    }

    func editNote(line: Int) {
        editingLine = line
        noteDraft = notes[noteKey(line)] ?? ""
    }
}
