import AppKit
import Foundation
import Testing
@testable import Kit

@MainActor
@Suite struct RemotePtyTransportTests {
    @Test func buildsWebSocketAttachURLFromHTTPAndHTTPS() {
        let httpURL = RemotePtyTransport.attachURL(
            baseURL: URL(string: "http://127.0.0.1:4242")!,
            sessionID: "sess_1",
            terminalID: "term_abc"
        )
        #expect(httpURL?.absoluteString == "ws://127.0.0.1:4242/v1/sessions/sess_1/terminals/term_abc/attach")

        let httpsURL = RemotePtyTransport.attachURL(
            baseURL: URL(string: "https://kit.example.com/api/")!,
            sessionID: "sess_2",
            terminalID: "term_xyz"
        )
        #expect(httpsURL?.absoluteString == "wss://kit.example.com/api/v1/sessions/sess_2/terminals/term_xyz/attach")
    }

    @Test func encodesAndDecodesWireMessages() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let input = RemoteTerminalClientMessage(type: .input, data: Data("ls\r".utf8))
        let roundTrippedInput = try decoder.decode(RemoteTerminalClientMessage.self, from: encoder.encode(input))
        #expect(roundTrippedInput == input)

        let resize = RemoteTerminalClientMessage(type: .resize, columns: 120, lines: 40)
        let roundTrippedResize = try decoder.decode(RemoteTerminalClientMessage.self, from: encoder.encode(resize))
        #expect(roundTrippedResize == resize)
    }

    @Test func handlesSnapshotOutputMetadataAndExit() {
        let transport = RemotePtyTransport(url: URL(string: "ws://127.0.0.1:4242/attach")!)
        var snapshots: [[UInt8]] = []
        var outputs: [[UInt8]] = []
        var titles: [String] = []
        var exitCode: Int32?

        transport.onSnapshot = { bytes, _ in snapshots.append(bytes) }
        transport.onOutput = { bytes in outputs.append(bytes) }
        transport.onMetadata = { meta in if let title = meta.title { titles.append(title) } }
        transport.onExit = { code in exitCode = code }

        let meta = RemoteTerminalMetadata(
            id: "term_1",
            sessionId: "sess_1",
            title: "vim",
            directory: "/tmp",
            columns: 80,
            lines: 24,
            hasForegroundProcess: true,
            running: true,
            exitStatus: nil,
            createdAt: nil
        )
        transport.handle(RemoteTerminalServerMessage(type: .snapshot, data: Data("INIT".utf8), metadata: meta))
        #expect(snapshots == [Array("INIT".utf8)])
        #expect(transport.hasForegroundProcess)
        #expect(titles == ["vim"])

        transport.handle(RemoteTerminalServerMessage(type: .output, data: Data("LIVE".utf8)))
        #expect(outputs == [Array("LIVE".utf8)])

        let exitMeta = RemoteTerminalMetadata(
            id: "term_1",
            sessionId: "sess_1",
            title: "vim",
            directory: "/tmp",
            columns: 80,
            lines: 24,
            hasForegroundProcess: false,
            running: false,
            exitStatus: 42,
            createdAt: nil
        )
        transport.handle(RemoteTerminalServerMessage(type: .exit, metadata: exitMeta))
        #expect(!transport.isRunning)
        #expect(!transport.hasForegroundProcess)
        #expect(exitCode == 42)
    }

    @Test func buffersTypeAheadAndDeduplicatesInitialResizeUntilConnected() throws {
        let transport = RemotePtyTransport()
        var sent: [RemoteTerminalClientMessage] = []
        transport.sendHook = { sent.append($0) }

        try transport.start(columns: 80, lines: 24, widthPx: 0, heightPx: 0)
        // Frame-0 layout resizes the terminal to its real tile size before connect().
        transport.resize(columns: 132, lines: 42, widthPx: 0, heightPx: 0)
        // User types keystrokes immediately on Frame 0 while createTerminal is in flight.
        transport.write(Array("git ".utf8))
        transport.write(Array("status\r".utf8))
        #expect(sent.isEmpty)

        // Server created the terminal directly at 132×42: no redundant resize frame,
        // and both type-ahead chunks flush in FIFO order.
        transport.connect(task: nil, initialColumns: 132, initialLines: 42)
        #expect(sent == [
            RemoteTerminalClientMessage(type: .input, data: Data("git ".utf8)),
            RemoteTerminalClientMessage(type: .input, data: Data("status\r".utf8)),
        ])

        // Same-size resize is ignored; a real resize sends once.
        transport.resize(columns: 132, lines: 42, widthPx: 0, heightPx: 0)
        #expect(sent.count == 2)
        transport.resize(columns: 140, lines: 48, widthPx: 0, heightPx: 0)
        #expect(sent.last == RemoteTerminalClientMessage(type: .resize, columns: 140, lines: 48))
    }

    @Test func postLayoutMarkerFocusesTerminalVtView() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        defer { window.close() }
        let content = try #require(window.contentView)

        let workspace = WorkspaceState()
        let tab = workspace.openTerminal(directory: "/tmp")
        let pane = WorkspacePane.terminal(tab.id)
        let tileID = workspace.focusedTile

        let bridge = WorkspaceFocusBridge.BridgeView()
        bridge.frame = content.bounds
        content.addSubview(bridge)
        bridge.update(
            workspace: workspace,
            frames: [tileID: content.bounds],
            overlayOpen: { false }
        )

        // Initial sync fires before the terminal marker has non-zero bounds.
        let marker = FocusTargetMarker.MarkerView(frame: .zero)
        marker.pane = pane
        content.addSubview(marker)

        let terminal = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: RemotePtyTransport())
        terminal.frame = .zero
        content.addSubview(terminal)
        bridge.sync()
        #expect(window.firstResponder !== terminal.vtView)

        // Layout assigns real frames to both the terminal and its focus marker.
        terminal.frame = content.bounds
        marker.frame = content.bounds
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))

        #expect(window.firstResponder === terminal.vtView)
    }
}
