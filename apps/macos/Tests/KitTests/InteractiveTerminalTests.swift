import AppKit
import Foundation
import Testing
@testable import Kit

@MainActor private final class MockTerminalTransport: TerminalTransport {
    private(set) var isRunning = false
    var hasForegroundProcess = false
    private(set) var written: [[UInt8]] = []
    private(set) var lastResize: (UInt16, UInt16, UInt16, UInt16)?

    var onOutput: (([UInt8]) -> Void)?
    var onExit: ((Int32) -> Void)?

    func start(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16) throws {
        isRunning = true
        lastResize = (columns, lines, widthPx, heightPx)
    }

    func write(_ bytes: [UInt8]) {
        written.append(bytes)
    }

    func resize(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16) {
        lastResize = (columns, lines, widthPx, heightPx)
    }

    func close() {
        isRunning = false
    }

    func emitOutput(_ text: String) {
        onOutput?(Array(text.utf8))
    }
}

@MainActor private final class MockOwner: InteractiveTerminalOwner {
    var titles: [String] = []
    var directories: [String] = []
    var bells = 0
    var exitStatus: Int32?

    func interactiveTerminal(_ view: InteractiveTerminalView, titleChanged title: String) {
        titles.append(title)
    }
    func interactiveTerminal(_ view: InteractiveTerminalView, directoryChanged directory: String) {
        directories.append(directory)
    }
    func interactiveTerminalRangBell(_ view: InteractiveTerminalView) {
        bells += 1
    }
    func interactiveTerminal(_ view: InteractiveTerminalView, exitedWithStatus status: Int32) {
        exitStatus = status
    }
}

@MainActor struct InteractiveTerminalTests {
    @Test func interactiveEffectsRouteTitlePwdBellAndWritePty() throws {
        let transport = MockTerminalTransport()
        let owner = MockOwner()
        let view = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        view.owner = owner
        try view.start()

        // OSC 2 title, OSC 7 pwd, BEL, and DSR query (CSI 6 n -> write_pty reply).
        transport.emitOutput("\u{1B}]2;My Shell\u{07}\u{1B}]7;file:///tmp\u{07}\u{07}\u{1B}[6n")

        #expect(owner.titles.contains("My Shell"))
        #expect(owner.directories.contains("file:///tmp"))
        #expect(owner.bells == 1)
        #expect(!transport.written.isEmpty)

        view.close()
        #expect(!transport.isRunning)
    }

    @Test func sendTextRespectsBracketedPasteMode() throws {
        let transport = MockTerminalTransport()
        let view = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        try view.start()

        // Without bracketed paste, newline normalizes to CR.
        view.sendText("a\nb")
        #expect(transport.written.last == Array("a\rb".utf8))

        // Enable DEC mode 2004 (bracketed paste).
        transport.emitOutput("\u{1B}[?2004h")
        view.sendText("x\ny")
        #expect(transport.written.last == Array("\u{1B}[200~x\ny\u{1B}[201~".utf8))

        view.close()
    }

    @Test func localPtyStartsEchoesAndExitsCleanly() async throws {
        let transport = LocalPtyTransport(directory: "/tmp", shell: "/bin/sh", initialInput: "echo KIT_PTY_OK; exit 0\r")
        var collected = Data()
        var exited: Int32?
        transport.onOutput = { collected.append(contentsOf: $0) }
        transport.onExit = { exited = $0 }

        try transport.start(columns: 80, lines: 24, widthPx: 640, heightPx: 384)
        try await eventually {
            String(decoding: collected, as: UTF8.self).contains("KIT_PTY_OK") && exited == 0
        }
        #expect(!transport.isRunning)
    }

    @Test func encodesSGRMouseEventsOnlyWhenReportingEnabled() throws {
        let transport = MockTerminalTransport()
        let view = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        try view.start()

        let click = VtMouseEvent(kind: .press, button: .left, point: VtGridPoint(column: 9, row: 4), modifiers: [])
        let release = VtMouseEvent(kind: .release, button: .left, point: VtGridPoint(column: 9, row: 4), modifiers: [])

        // Disabled by default.
        #expect(view.encodeMouse(click).isEmpty)

        // Enable normal button tracking (1000) + SGR coordinates (1006).
        transport.emitOutput("\u{1B}[?1000h\u{1B}[?1006h")
        #expect(String(decoding: view.encodeMouse(click), as: UTF8.self) == "\u{1B}[<0;10;5M")
        #expect(String(decoding: view.encodeMouse(release), as: UTF8.self) == "\u{1B}[<0;10;5m")

        // Drag ignored without 1002/1003; enabled with 1002.
        let drag = VtMouseEvent(kind: .drag, button: .left, point: VtGridPoint(column: 10, row: 4), modifiers: [])
        #expect(view.encodeMouse(drag).isEmpty)
        transport.emitOutput("\u{1B}[?1002h")
        #expect(String(decoding: view.encodeMouse(drag), as: UTF8.self) == "\u{1B}[<32;11;5M")

        // Scroll up sends button 64.
        let scroll = VtMouseEvent(kind: .scrollUp, button: .none, point: VtGridPoint(column: 9, row: 4), modifiers: [])
        #expect(String(decoding: view.encodeMouse(scroll), as: UTF8.self) == "\u{1B}[<64;10;5M")

        view.close()
    }

    @Test func localPtyDetectsForegroundProcess() async throws {
        let transport = LocalPtyTransport(
            directory: NSTemporaryDirectory(),
            shell: "/bin/sh",
            initialInput: nil
        )
        defer { transport.close() }
        try transport.start(columns: 80, lines: 24, widthPx: 640, heightPx: 384)
        // Wait briefly for the shell prompt to settle.
        try await Task.sleep(for: .milliseconds(150))
        #expect(transport.isRunning)
        #expect(!transport.hasForegroundProcess)

        // Start a foreground sleep that outlives any wait, and confirm
        // TIOCGPGRP reports a different process group. A short one could end
        // before a loaded machine noticed it.
        transport.write(Array("set -m; sleep 300\n".utf8))
        try await eventually {
            transport.hasForegroundProcess
        }

        // Send Ctrl-C to interrupt the foreground command; shell returns to idle.
        transport.write([0x03])
        try await eventually {
            !transport.hasForegroundProcess
        }
    }
}
