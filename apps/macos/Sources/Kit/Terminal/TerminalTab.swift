import AppKit
import KitClient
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
/// (local POSIX PTY today, remote server PTY later).
///
/// The shell starts when the tab is first shown, so a terminal restored in a
/// background session costs nothing until it's seen.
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

    /// The terminal's view, starting the PTY shell on first use. Nil once it
    /// has failed to start.
    func view(theme: MicaTheme? = nil) -> NSView? {
        if let terminalView { return terminalView }
        guard failure == nil else { return nil }
        do {
            let cwd = Self.startingDirectory(directory)
            let transport = LocalPtyTransport(directory: cwd, initialInput: initialInput)
            let resolvedTheme = theme ?? MicaTheme(dark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
            let interactive = try InteractiveTerminalView(theme: resolvedTheme, transport: transport)
            interactive.owner = self
            try interactive.start()
            terminalView = interactive
            return interactive
        } catch {
            failure = error.localizedDescription
            return nil
        }
    }

    /// Applies Kit theme/font updates to the running terminal view.
    func update(theme: MicaTheme, fontFamily: String? = nil, fontSize: CGFloat? = nil) {
        terminalView?.update(theme: theme, fontFamily: fontFamily, fontSize: fontSize)
    }

    /// Whether closing the tab would interrupt a foreground command.
    var needsConfirmClose: Bool { terminalView?.transport.hasForegroundProcess ?? false }
    /// The window showing the terminal, if it's on screen.
    var window: NSWindow? { terminalView?.window }

    /// Attaches this tab to a server-authoritative terminal via `client`,
    /// creating one when `remoteTerminalID` is nil. When `client` is present
    /// but `sessionID` is not yet populated, returns `nil` so the pane waits
    /// instead of silently spawning a local PTY. Falls back to `view(theme:)`
    /// only when `client` is nil (offline/fixture connections).
    func open(client: (any TerminalClient)?, sessionID: String?, theme: MicaTheme) async -> NSView? {
        if let terminalView { return terminalView }
        guard failure == nil else { return nil }
        guard let client else {
            return view(theme: theme)
        }
        guard let sessionID, !sessionID.isEmpty else {
            return nil
        }
        do {
            let termID: String
            if let existing = remoteTerminalID {
                termID = existing
            } else {
                let cwd = directory.isEmpty ? nil : directory
                let created = try await client.createTerminal(
                    session: sessionID,
                    directory: cwd,
                    command: nil,
                    columns: 80,
                    lines: 24
                )
                termID = created.id
                remoteTerminalID = termID
            }
            remoteClient = client
            remoteSessionID = sessionID
            let attachRequest = try await client.terminalAttachRequest(session: sessionID, terminalID: termID)
            let transport = RemotePtyTransport(request: attachRequest)
            let interactive = try InteractiveTerminalView(theme: theme, transport: transport)
            interactive.owner = self
            try interactive.start()
            terminalView = interactive
            if let initialInput, !initialInput.isEmpty {
                interactive.sendText(initialInput)
            }
            return interactive
        } catch {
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
