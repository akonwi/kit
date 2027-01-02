import AppKit
import KitClient
import KitTerminal
import Observation

/// Something a terminal tab asks of the workspace holding it.
enum TerminalTabRequest {
    /// The shell exited.
    case close
    case bell
    case notification(title: String, body: String)
    /// A link the user ⌘-clicked.
    case openURL(URL)
}

/// One terminal tab: its shell's title and working directory, and the view
/// running it. Backed by `InteractiveTerminalView` (`libghostty-vt` +
/// Kit-native Core Text / Core Graphics renderer) and a `TerminalTransport`
/// (`RemotePtyTransport` when connected to a Kit Server, `LocalPtyTransport`
/// for offline/fixture fallback).
///
/// The view mounts synchronously on Frame 0 when the tab is shown so focus,
/// cursor rendering, real grid dimensions, and type-ahead keystrokes work
/// immediately while the server terminal attaches.
@MainActor @Observable
final class TerminalTab: Identifiable {
    let id: UUID
    /// The shell's working directory, as OSC 7 last reported it. Relaunch
    /// starts the new shell here.
    private(set) var directory: String
    /// The title the shell set: the directory at a prompt, or the command
    /// that's running.
    private(set) var shellTitle = ""
    /// Whether a bell rang, or the shell posted a notification, while the
    /// tab wasn't on screen.
    var bell = false
    /// Why the terminal couldn't start.
    private(set) var failure: String?
    @ObservationIgnored private var terminalView: InteractiveTerminalView?
    @ObservationIgnored private var remoteTransport: RemotePtyTransport?
    @ObservationIgnored private var remoteConnected = false
    @ObservationIgnored private var remoteConnecting = false
    @ObservationIgnored private var sentInitialInput = false
    /// Server-authoritative terminal ID when backed by `RemotePtyTransport`.
    private(set) var remoteTerminalID: String?
    @ObservationIgnored private var remoteClient: (any TerminalClient)?
    @ObservationIgnored private var remoteSessionID: String?
    @ObservationIgnored var onRequest: (@MainActor (TerminalTabRequest) -> Void)?
    /// Typed into the shell when it starts, such as a command to run. It is
    /// not restored with the tab.
    @ObservationIgnored private let initialInput: String?

    init(id: UUID = UUID(), directory: String, initialInput: String? = nil) {
        self.id = id
        self.directory = directory
        self.initialInput = initialInput
    }

    /// The tab's name: the shell's title, or "Terminal" until it sets one.
    var title: String { shellTitle.isEmpty ? "Terminal" : shellTitle }

    /// Synchronously prepares the terminal's `NSView` so `TerminalPane` can
    /// mount and focus it on Frame 0 without mutating tracked `@Observable`
    /// properties during SwiftUI body evaluation.
    func prepareView(client: (any TerminalClient)?, theme: MicaTheme) -> NSView? {
        if let terminalView { return terminalView }
        guard failure == nil else { return nil }
        do {
            if client != nil {
                let transport = RemotePtyTransport()
                let interactive = try Self.interactiveView(theme: theme, transport: transport)
                interactive.owner = self
                try interactive.start()
                remoteTransport = transport
                terminalView = interactive
                return interactive
            } else {
                let cwd = Self.startingDirectory(directory)
                let transport = LocalPtyTransport(directory: cwd, initialInput: initialInput)
                let interactive = try Self.interactiveView(theme: theme, transport: transport)
                interactive.owner = self
                terminalView = interactive
                return interactive
            }
        } catch {
            return nil
        }
    }

    private static func interactiveView(theme: MicaTheme, transport: any TerminalTransport) throws -> InteractiveTerminalView {
        let typography = Typography.shared
        return try InteractiveTerminalView(theme: TerminalTheme(theme), fontFamily: typography.monoFamily,
                                           fontSize: typography.monoSize, transport: transport)
    }

    /// The terminal's view, starting a local PTY shell synchronously on first
    /// use. Nil once it has failed to start.
    func view(theme: MicaTheme? = nil) -> NSView? {
        if let terminalView {
            if !terminalView.transport.isRunning {
                do {
                    try terminalView.start()
                } catch {
                    failure = error.localizedDescription
                    return nil
                }
            }
            return terminalView
        }
        guard failure == nil else { return nil }
        let resolvedTheme = theme ?? MicaTheme(dark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        guard let prepared = prepareView(client: nil, theme: resolvedTheme) as? InteractiveTerminalView else {
            failure = "The terminal couldn’t start."
            return nil
        }
        do {
            try prepared.start()
            return prepared
        } catch {
            terminalView = nil
            failure = error.localizedDescription
            return nil
        }
    }

    /// Applies Kit theme/font updates to the running terminal view.
    func update(theme: MicaTheme, fontFamily: String? = nil, fontSize: CGFloat? = nil) {
        terminalView?.update(theme: TerminalTheme(theme), fontFamily: fontFamily, fontSize: fontSize)
    }

    /// Whether closing the tab would interrupt a foreground command.
    var needsConfirmClose: Bool { terminalView?.transport.hasForegroundProcess ?? false }
    /// The window showing the terminal, if it's on screen.
    var window: NSWindow? { terminalView?.window }

    /// Connects the Frame-0 terminal view to a server-authoritative terminal
    /// via `client` (or starts the local fallback PTY when `client` is nil).
    /// When `client` is present but `sessionID` is not yet populated, keeps the
    /// view mounted and waits until `sessionID` arrives.
    func open(client: (any TerminalClient)?, sessionID: String?, theme: MicaTheme) async -> NSView? {
        guard failure == nil else { return nil }
        guard let client else {
            // Allow one layout pass before forking the local PTY so it starts at
            // the pane's actual grid dimensions instead of 80×24.
            if let existing = terminalView, existing.superview != nil, !existing.transport.isRunning {
                await Task.yield()
            }
            return view(theme: theme)
        }
        guard let interactive = prepareView(client: client, theme: theme) as? InteractiveTerminalView,
              let transport = remoteTransport else {
            failure = "The terminal couldn’t start."
            return nil
        }
        if remoteConnected || remoteConnecting {
            return interactive
        }
        guard let sessionID, !sessionID.isEmpty else {
            return interactive
        }

        remoteConnecting = true
        defer { remoteConnecting = false }

        // Yield once so LiveViewHost finishes laying out the Frame-0 view and
        // gridSize reflects the actual tile dimensions.
        if interactive.window == nil || interactive.bounds.size == NSSize(width: 800, height: 600) {
            await Task.yield()
        }
        guard !Task.isCancelled else { return interactive }

        let initialSize = transport.desiredSize ?? interactive.gridSize
        do {
            let termID: String
            let serverCols: UInt16
            let serverLines: UInt16
            if let existing = remoteTerminalID {
                termID = existing
                serverCols = 0
                serverLines = 0
            } else {
                let cwd = directory.isEmpty ? nil : directory
                let created = try await client.createTerminal(
                    session: sessionID,
                    directory: cwd,
                    command: nil,
                    columns: initialSize.columns,
                    lines: initialSize.lines
                )
                termID = created.id
                serverCols = created.columns
                serverLines = created.lines
                remoteTerminalID = termID
            }
            remoteClient = client
            remoteSessionID = sessionID
            if !sentInitialInput, let initialInput, !initialInput.isEmpty {
                sentInitialInput = true
                interactive.sendText(initialInput)
            }
            let wsTask = try await client.terminalWebSocketTask(session: sessionID, terminalID: termID)
            transport.connect(task: wsTask, initialColumns: serverCols, initialLines: serverLines)
            remoteConnected = true
            return interactive
        } catch {
            guard !Task.isCancelled else { return interactive }
            interactive.close()
            terminalView = nil
            remoteTransport = nil
            remoteConnected = false
            failure = error.localizedDescription
            return nil
        }
    }

    /// Ends the shell (and deletes the server-side terminal when remote-backed).
    func close() {
        let client = remoteClient
        let sessionID = remoteSessionID
        let termID = remoteTerminalID
        remoteClient = nil
        remoteSessionID = nil
        remoteTerminalID = nil
        remoteConnected = false
        remoteConnecting = false
        remoteTransport = nil
        terminalView?.close()
        terminalView = nil
        onRequest = nil
        if let client, let sessionID, let termID {
            Task { try? await client.deleteTerminal(session: sessionID, terminalID: termID) }
        }
    }

    /// `path` if it is a directory on this Mac, else the home directory.
    static func startingDirectory(_ path: String) -> String {
        var isDirectory: ObjCBool = false
        if !path.isEmpty, FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
            return path
        }
        return NSHomeDirectory()
    }
}

extension TerminalTab: InteractiveTerminalOwner {
    func interactiveTerminal(_ view: InteractiveTerminalView, titleChanged title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != shellTitle { shellTitle = trimmed }
    }

    func interactiveTerminal(_ view: InteractiveTerminalView, directoryChanged directory: String) {
        // OSC 7 may report a file URL; keep only paths on this Mac.
        let local = URL(string: directory).flatMap { $0.isFileURL ? $0.path : nil } ?? directory
        if local.hasPrefix("/"), local != self.directory { self.directory = local }
    }

    func interactiveTerminalRangBell(_ view: InteractiveTerminalView) {
        onRequest?(.bell)
    }

    func interactiveTerminal(_ view: InteractiveTerminalView, exitedWithStatus status: Int32) {
        onRequest?(.close)
    }
}
