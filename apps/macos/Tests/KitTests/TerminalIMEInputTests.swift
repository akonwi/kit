import AppKit
import Testing
@testable import Kit

@MainActor private final class IMETerminalTransport: TerminalTransport {
    var isRunning = false
    var hasForegroundProcess = false
    var onOutput: (([UInt8]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var written: [[UInt8]] = []

    func start(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16) throws {
        isRunning = true
    }
    func write(_ bytes: [UInt8]) { written.append(bytes) }
    func resize(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16) {}
    func close() { isRunning = false }
}

/// Synthetic AppKit input only: no application launch, PTY, or server.
@MainActor struct TerminalIMEInputTests {
    private let noReplacement = NSRange(location: NSNotFound, length: 0)

    private func key(_ code: UInt16, _ text: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: 0, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
        ))
    }

    @Test func markedTextStaysLocalAndAttributedCommitIsWrittenOnceWithoutPasteWrapping() throws {
        let transport = IMETerminalTransport()
        let terminal = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        defer { terminal.close() }
        let view = terminal.vtView
        terminal.grid.write(Array("\u{1B}[?2004h".utf8))
        let initialFrame = try terminal.grid.frameSnapshot()

        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: noReplacement)
        view.setMarkedText(NSAttributedString(string: "日本語"), selectedRange: NSRange(location: 3, length: 0), replacementRange: noReplacement)
        #expect(view.hasMarkedText())
        #expect(view.markedRange() == NSRange(location: 0, length: 3))
        #expect(view.selectedRange() == NSRange(location: 3, length: 0))
        var actual = noReplacement
        let preedit = view.attributedSubstring(forProposedRange: NSRange(location: 0, length: 100), actualRange: &actual)
        #expect(preedit?.string == "日本語")
        #expect(actual == NSRange(location: 0, length: 3))
        #expect(transport.written == [])
        #expect(try terminal.grid.frameSnapshot().rows == initialFrame.rows)

        view.insertText(NSAttributedString(string: "日本語🙂"), replacementRange: noReplacement)
        #expect(transport.written == [Array("日本語🙂".utf8)])
        #expect(!view.hasMarkedText())
        #expect(view.markedRange().location == NSNotFound)
    }

    @Test func replacementAndSelectionUseUTF16AndCancellationSendsNothing() throws {
        let transport = IMETerminalTransport()
        let terminal = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        defer { terminal.close() }
        let view = terminal.vtView
        view.setMarkedText("🙂a", selectedRange: NSRange(location: 3, length: 0), replacementRange: noReplacement)
        view.setMarkedText("字", selectedRange: NSRange(location: 99, length: 99), replacementRange: NSRange(location: 2, length: 1))
        #expect(view.markedRange() == NSRange(location: 0, length: 3))
        #expect(view.selectedRange() == NSRange(location: 3, length: 0))
        #expect(view.attributedSubstring(forProposedRange: view.markedRange(), actualRange: nil)?.string == "🙂字")
        view.unmarkText()
        #expect(!view.hasMarkedText())
        #expect(transport.written == [])
    }

    @Test func ordinaryTypingAndTerminalControlKeysReachTransport() throws {
        let transport = IMETerminalTransport()
        let terminal = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        defer { terminal.close() }
        let view = terminal.vtView
        view.keyDown(with: try key(0, "a"))
        view.keyDown(with: try key(8, "c", modifiers: .control))
        view.keyDown(with: try key(123, "\u{F702}"))
        view.keyDown(with: try key(36, "\r"))
        view.keyDown(with: try key(2, "d", modifiers: .option))
        #expect(transport.written == [[0x61], [0x03], [0x1B, 0x5B, 0x44], [0x0D], [0x1B, 0x64]])
        terminal.grid.write(Array("\u{1B}[?1h".utf8))
        view.keyDown(with: try key(126, "\u{F700}"))
        #expect(transport.written.last == [0x1B, 0x4F, 0x41])
    }

    @Test func readOnlyRejectsCompositionAndCloseDiscardsPendingInput() throws {
        let readOnly = TerminalVtView(theme: MicaTheme(dark: true))
        readOnly.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: noReplacement)
        readOnly.insertText("確定", replacementRange: noReplacement)
        #expect(!readOnly.hasMarkedText())

        let transport = IMETerminalTransport()
        let terminal = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        terminal.vtView.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: noReplacement)
        terminal.close()
        #expect(!terminal.vtView.hasMarkedText())
        terminal.vtView.insertText("確定", replacementRange: noReplacement)
        #expect(transport.written == [])
    }

    @Test func focusLossDiscardsPreeditWithoutCommittingIt() throws {
        let transport = IMETerminalTransport()
        let terminal = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        defer { terminal.close() }
        let view = terminal.vtView
        view.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: noReplacement)
        #expect(view.resignFirstResponder())
        #expect(!view.hasMarkedText())
        #expect(view.markedRange().location == NSNotFound)
        #expect(transport.written == [])
    }

    @Test func preeditCommandsNeverLeakReturnOrEscapeToTransport() throws {
        let transport = IMETerminalTransport()
        let terminal = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        defer { terminal.close() }
        let view = terminal.vtView
        view.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: noReplacement)
        view.keyDown(with: try key(36, "\r"))
        #expect(transport.written == [])
        view.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: noReplacement)
        view.keyDown(with: try key(53, "\u{1B}"))
        #expect(transport.written == [])
    }

    @Test func candidateAnchorTracksLiveCursorWithoutDrawing() throws {
        let transport = IMETerminalTransport()
        let terminal = try InteractiveTerminalView(theme: MicaTheme(dark: true), transport: transport)
        defer { terminal.close() }
        let first = terminal.vtView.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        terminal.grid.write(Array("abc\r\n".utf8))
        let next = terminal.vtView.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        #expect(next.minX == first.minX)
        // firstRect returns screen coordinates: moving down one terminal row
        // decreases the screen's bottom-up Y coordinate by exactly one cell.
        #expect(next.minY == first.minY - first.height)
        #expect(next.height > 0)
        #expect(next.width > 0)
    }
}
