import AppKit
import KitTerminal
import SwiftUI

/// The bundle's principal class.
@objc(KitApplication)
final class KitApplication: NSApplication {}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // The delegate owns the registry so termination never depends on casting
    // SwiftUI's NSApp.delegate wrapper back to our adapted delegate.
    let sessionWindows: SessionWindowRegistry
    override init() {
        sessionWindows = SessionWindowRegistry(servers: ServerDirectory())
        sessionWindows.onRestored = { SetUpKitModel.shared.windowsRestored = true }
        super.init()
        LaunchMetrics.mark(.delegateInit)
    }
    init(sessionWindows: SessionWindowRegistry) {
        self.sessionWindows = sessionWindows
        super.init()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quitting ends every shell; ask first if a command is running.
        let busy = sessionWindows.liveModels.flatMap(\.busyTerminals)
        if !busy.isEmpty, TerminalCloseConfirmation.makeAlert(busy, scope: .quit).runModal() != .alertFirstButtonReturn {
            return .terminateCancel
        }
        sessionWindows.captureBeforeQuit()
        sessionWindows.terminating = true
        return .terminateNow
    }
    func applicationWillFinishLaunching(_ notification: Notification) {
        LaunchMetrics.mark(.willFinishLaunching)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchMetrics.mark(.didFinishLaunching)
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Saved servers connect when Kit opens, whether or not a tab uses them.
        sessionWindows.servers.start()
        let windows = sessionWindows
        // The included Kit Server is installed, and started when no server
        // runs. A running server keeps running (ADR 0076). The checklist
        // then reads a login shell to find its kit, which changes nothing.
        Task {
            await KitServerModel.shared.launch()
            windows.servers.refresh()
            // Kit Server updates between app releases (ADR 0079), once the
            // included one is installed.
            KitServerUpdater.shared.start()
            await SetUpKitModel.shared.check()
        }
        AppUpdater.shared.frontWindow = { windows.frontmost()?.window }
        AppUpdater.shared.start()
        // Downloaded files from a run that didn't quit cleanly go now.
        Task.detached(priority: .utility) { _ = FileDownloadStore.shared }
    }

    /// Finder's Open With: Kit is one of the apps that open HTML files,
    /// never their default, and shows them in a session's browser tab.
    func application(_ application: NSApplication, open urls: [URL]) {
        sessionWindows.openLocalPages(urls)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        sessionWindows.servers.refresh()
        Task { await KitServerModel.shared.refresh() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        FileDownloadStore.deleteSharedFiles()
    }
}

/// The executable's entry point. ssh runs this executable as its askpass
/// helper too (ADR 0045); that run answers ssh and exits before the app starts.
@main
enum KitMain {
    static func main() {
        if let status = Askpass.runIfRequested() { exit(status) }
        MainActor.assumeIsolated {
            LaunchMetrics.mark(.main)
            LaunchMetrics.observeWindows()
        }
        #if KIT_STREAMING_PLAYGROUND
        StreamingPlaygroundApp.main()
        #else
        KitApp.main()
        #endif
    }
}

struct KitApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var themeLibrary: NativeThemeLibrary
    private var windows: SessionWindowRegistry { delegate.sessionWindows }

    init() {
        EditorAccessibility.install()
        Typography.registerFonts()
        ThemeConfiguration.migrate(in: .standard)
        let library = NativeThemeLibrary()
        var configuration = ThemeConfiguration.decode(UserDefaults.standard.string(forKey: "themeConfiguration") ?? "")
        if configuration.normalize(installed: library.themes) {
            UserDefaults.standard.set(configuration.json, forKey: "themeConfiguration")
        }
        _themeLibrary = State(initialValue: library)
        LaunchMetrics.mark(.appInit)
    }

    var body: some Scene {
        WindowGroup("Kit", id: "session", for: SessionWindowRequest.self) { $request in
            SessionWindowRoot(request: $request, windows: windows)
                .environment(\.installedThemes, themeLibrary.themes)
                .environment(\.reloadThemes, { [themeLibrary] in themeLibrary.reload() })
        }
        defaultValue: { windows.defaultRequest() }
        // Files Finder opens go to the app delegate, which shows them in a
        // session's window, rather than each opening a new window.
        .handlesExternalEvents(matching: [])

        .defaultSize(width: 1220, height: 880)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            UpdateCommands()
            SessionCommands(windows: windows)
            TileCommands()
            FindCommands()
            TranscriptCommands()
            SidebarCommands()
        }
        Settings {
            SettingsView(themeLibrary: themeLibrary, windows: windows)
                .environment(\.installedThemes, themeLibrary.themes)
                .environment(\.serverDirectory, windows.servers)
        }
    }
}

/// Kit › Check for Updates… and Kit › Release Notes (ADR 0048, ADR 0078).
private struct UpdateCommands: Commands {
    @Environment(\.openURL) private var openURL

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                AppUpdater.shared.checkFromMenu()
                Task { await KitServerUpdater.shared.check() }
            }
            Button("Release Notes") { Task { await AppUpdater.shared.showReleaseNotes { openURL($0) } } }
            InstallKitCommand(model: .shared)
        }
    }
}

/// Kit › Install kit Command…, while Set up Kit has an action for the
/// login shell's kit: Homebrew's formula, or none while Kit's link isn't
/// installed yet. It confirms what it changes first (ADR 0076).
private struct InstallKitCommand: View {
    let model: SetUpKitModel

    var body: some View {
        if model.allowed, model.plan != nil {
            Button("Install kit Command…") { confirmAndPerform(model) }
        }
    }
}

private struct SessionCommands: Commands {
    let windows: SessionWindowRegistry
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.sessionWindow) private var window
    @AppStorage(SessionTabPlacement.storageKey) private var placement = SessionTabPlacement.side

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Tab") { window?.openLauncher() }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(window == nil)
            Button("New Window") { openWindow(id: "session", value: SessionWindowRequest(windowID: UUID())) }
                .keyboardShortcut("n", modifiers: .command)
            Divider()
            Button("Close Tab") { closeTab() }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(window == nil)
            Button("Close Session Tab") { closeSessionTab() }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(window == nil)
        }
        CommandMenu("Session") {
            Button("Command Palette…") { store?.ui.palette = true }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(store == nil)
            Button("Subagents…") {
                store?.ui.subagentsPresented = true
                store?.ui.palette = true
            }.disabled(store?.selected == nil)
            Divider()
            let canStep = window?.canSelectAdjacent(in: placement) ?? false
            Button("Show Previous Tab") { window?.selectAdjacent(-1, in: placement) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(!canStep)
            Button("Show Next Tab") { window?.selectAdjacent(1, in: placement) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(!canStep)
            Divider()
            let numbered = window?.numberedRows(placement).count ?? 0
            ForEach(1...SessionWindowModel.numberedShortcuts, id: \.self) { number in
                Button("Show Tab \(number)") {
                    // A closed parent opens as clicking its row does.
                    if let window, let parent = window.select(index: number - 1, in: placement) {
                        windows.open(parent, from: window)
                    }
                }
                .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command)
                .disabled(numbered < number)
            }
            Divider()
            Picker("Session Tabs", selection: $placement) {
                Text("In Sidebar").tag(SessionTabPlacement.side)
                Text("On Top").tag(SessionTabPlacement.top)
            }
        }
    }

    private var store: SessionStore? { window?.selectedTab.store }

    /// Closes the focused tile's selected tab. The Agent tab can't close, so
    /// on it, or without a session, this closes the session tab instead.
    private func closeTab() {
        if let store, store.selected != nil, store.ui.workspace.selected.closable {
            store.closePane(store.ui.workspace.selected)
        } else {
            closeSessionTab()
        }
    }

    /// Closes the selected session tab; a window showing only the launcher closes.
    private func closeSessionTab() {
        guard let window else { return }
        if window.tabs.count == 1, window.selectedTab.isLauncher {
            window.window?.performClose(nil)
        } else {
            window.requestClose(window.selectedTab, from: placement)
        }
    }
}

/// View › Full-Width Transcript: the Settings › Workspace preference, in
/// reach without opening Settings. It has no default shortcut; ⌃⌘F is
/// Enter Full Screen.
private struct TranscriptCommands: Commands {
    @AppStorage(TranscriptLayout.fullWidthKey) private var fullWidth = TranscriptLayout.fullWidthDefault

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Toggle("Full-Width Transcript", isOn: $fullWidth)
        }
    }
}

/// View › Hide Sidebar (⌘S), in the place macOS keeps it. It hides or shows
/// the focused window's session sidebar, with session tabs in the sidebar.
private struct SidebarCommands: Commands {
    @FocusedValue(\.sessionWindow) private var window
    @AppStorage(SessionTabPlacement.storageKey) private var placement = SessionTabPlacement.side

    var body: some Commands {
        CommandGroup(replacing: .sidebar) {
            Button(SessionSidebarCommand.title(hidden: window?.sidebarHidden == true)) { window?.toggleSidebar() }
                .keyboardShortcut(SessionSidebarCommand.shortcut)
                .disabled(!SessionSidebarCommand.enabled(window: window, placement: placement))
        }
    }
}

/// Edit › Find, for the focused tile's file tab or background task log tab.
/// Elsewhere the commands are disabled, so their keys reach the focused view
/// as they would without them.
private struct FindCommands: Commands {
    @FocusedValue(\.sessionWindow) private var window

    /// The focused tile's file tab's find bar, once its session's workspace shows.
    private var fileFind: FileFind? {
        guard let store = window?.selectedTab.store, store.selected != nil else { return nil }
        let workspace = store.ui.workspace
        return workspace.find(for: workspace.selected)
    }

    /// The focused tile's task log tab's find bar, once its session's workspace shows.
    private var taskFind: TaskTerminalSearchController? {
        guard let store = window?.selectedTab.store, store.selected != nil else { return nil }
        let workspace = store.ui.workspace
        return workspace.taskFind(for: workspace.selected)
    }

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Menu("Find") {
                let fileFind = fileFind
                let taskFind = taskFind
                let hasFind = fileFind != nil || taskFind != nil
                let hasQuery = (fileFind?.query.isEmpty == false) || (taskFind?.query.isEmpty == false)
                Button("Find…") {
                    if let fileFind { fileFind.open() }
                    else { taskFind?.open() }
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!hasFind)
                Button("Find Next") {
                    if let fileFind { fileFind.next() }
                    else { taskFind?.next() }
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!hasFind || !hasQuery)
                Button("Find Previous") {
                    if let fileFind { fileFind.previous() }
                    else { taskFind?.previous() }
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!hasFind || !hasQuery)
                Button("Use Selection for Find") {
                    if let fileFind { fileFind.useSelection() }
                    else { taskFind?.useSelection() }
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!hasFind)
            }
        }
    }
}

/// Workspace and tile commands for the selected session. Shortcuts follow
/// Ghostty's split bindings where they overlap.
private struct TileCommands: Commands {
    @FocusedValue(\.sessionWindow) private var window

    /// The selected session's store, once its workspace is showing.
    private var store: SessionStore? {
        guard let store = window?.selectedTab.store, store.selected != nil else { return nil }
        return store
    }
    private var workspace: WorkspaceState? { store?.ui.workspace }
    private var browser: BrowserTab? {
        guard let workspace else { return nil }
        return workspace.browser(workspace.selected)
    }

    var body: some Commands {
        CommandMenu("Tile") {
            Button("Open Diff") { workspace?.open(.review) }
                .disabled(!(store?.catalogClient is any DiffClient))
            Button("Open Scratchpad") { workspace?.open(.scratchpad) }
                .disabled(store?.canOpenScratchpad != true)
            Button("Open File…") { store?.showFiles(intent: "open") }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(store == nil || store?.unavailable == true)
            Button("Open File on This Mac…") { if let workspace { LocalFilePanel.open(into: workspace) } }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(workspace == nil)
            Button(workspace.map { $0.showsMarkdownSource($0.selected) } == true ? "Show Markdown Preview" : "Show Markdown Source") {
                if let workspace { workspace.toggleMarkdownSource(workspace.selected) }
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(workspace?.selected.isMarkdown != true)
            Button("New Screenshot") { browser?.startScreenshot() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(browser?.canScreenshot != true || browser?.screenshot != nil)
            Divider()
            Button("Split Right") { if let workspace { workspace.split(workspace.selected, .right) } }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(!(workspace.map { $0.canSplit($0.selected) } ?? false))
            Button("Split Down") { if let workspace { workspace.split(workspace.selected, .bottom) } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!(workspace.map { $0.canSplit($0.selected) } ?? false))
            Button(workspace?.zoomedTile == nil ? "Zoom Tile" : "Unzoom Tile") { workspace?.toggleZoom() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled((workspace?.root.tiles.count ?? 0) < 2)
            Button("Equalize Tiles") { workspace?.equalize() }
                .keyboardShortcut("=", modifiers: [.command, .control])
                .disabled((workspace?.root.tiles.count ?? 0) < 2)
            Button("Join All Tabs") { if let workspace { workspace.joinTiles(selecting: workspace.selected) } }
                .disabled((workspace?.root.tiles.count ?? 0) < 2)
            Divider()
            // Directional commands stay enabled and do nothing where there
            // is no tile that way. Gating them on the focused tile left a
            // shortcut disabled when the menu's state wasn't refreshed after
            // focus moved, so ⌘⌥← stopped working after ⌘⌥→.
            Menu("Focus Tile") {
                ForEach(Self.directions, id: \.0) { name, direction, key in
                    Button(name) { workspace?.focus(direction) }
                        .keyboardShortcut(key, modifiers: [.command, .option])
                        .disabled(workspace == nil)
                }
            }
            Menu("Move Tab") {
                ForEach(Self.directions, id: \.0) { name, direction, key in
                    Button(name) { workspace?.moveSelectedTab(direction) }
                        .keyboardShortcut(key, modifiers: [.command, .option, .shift])
                        .disabled(workspace == nil)
                }
            }
            Menu("Resize Tile") {
                ForEach(Self.directions, id: \.0) { name, direction, key in
                    Button("Move Divider \(name)") { workspace?.resize(direction) }
                        .keyboardShortcut(key, modifiers: [.command, .control])
                        .disabled(workspace == nil || workspace?.zoomedTile != nil)
                }
            }
            Divider()
            Button("Show Previous Tab in Tile") { workspace?.selectAdjacentTab(-1) }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
                .disabled(workspace?.canSelectAdjacentTab() != true)
            Button("Show Next Tab in Tile") { workspace?.selectAdjacentTab(1) }
                .keyboardShortcut(.tab, modifiers: .control)
                .disabled(workspace?.canSelectAdjacentTab() != true)
        }
    }

    private static let directions: [(String, TileDirection, KeyEquivalent)] = [
        ("Left", .left, .leftArrow), ("Right", .right, .rightArrow),
        ("Up", .up, .upArrow), ("Down", .down, .downArrow),
    ]
}
