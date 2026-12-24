import Foundation
import Testing
@testable import Kit

@MainActor struct TerminalVtGridTests {
    private func text(of row: [VtCell]) -> String {
        row.compactMap { $0.isSpacerTail ? nil : $0.text }.joined()
    }

    @Test func parsesStylesColorsAndReset() throws {
        let grid = try TerminalVtGrid(columns: 40, lines: 4)
        let input = "\u{1B}[1;3;4;9;38;2;20;168;95;48;2;10;40;80mA\u{1B}[0m\u{1B}[2;7;8mB\u{1B}[0mC"
        grid.write(Array(input.utf8))
        let frame = try grid.snapshot()

        let a = frame[0][0]
        #expect(a.text == "A")
        #expect(a.style.bold)
        #expect(a.style.italic)
        #expect(a.style.underline)
        #expect(a.style.strikethrough)
        #expect(a.foreground == VtRGB(r: 20, g: 168, b: 95))
        #expect(a.background == VtRGB(r: 10, g: 40, b: 80))

        let b = frame[0][1]
        #expect(b.text == "B")
        #expect(b.style.faint)
        #expect(b.style.inverse)
        #expect(b.style.invisible)

        let c = frame[0][2]
        #expect(c.text == "C")
        #expect(c.style == VtCellStyle())
        #expect(c.foreground == nil)
        #expect(c.background == nil)
    }

    @Test func handlesCarriageReturnRedrawsAndScrollback() throws {
        let grid = try TerminalVtGrid(columns: 16, lines: 3)
        var stream = DisplayOnlyANSIStream()
        let raw = "old\n0%\r42%\nline 2\nline 3\nline 4"
        grid.write(stream.filter(Data(raw.utf8), complete: true))

        let bar = grid.scrollbar()
        #expect(bar.isScrollable)
        #expect(bar.isAtBottom)

        grid.scrollToTop()
        #expect(!grid.scrollbar().isAtBottom)
        let topFrame = try grid.snapshot()
        #expect(text(of: topFrame[0]) == "old")
        #expect(text(of: topFrame[1]) == "42%")

        grid.scrollToBottom()
        #expect(grid.scrollbar().isAtBottom)
        let bottomFrame = try grid.snapshot()
        #expect(text(of: bottomFrame[2]) == "line 4")
    }

    @Test func supportsSelectionAndPlainTextExtraction() throws {
        let grid = try TerminalVtGrid(columns: 20, lines: 3)
        grid.write(Array("hello world\r\nsecond line".utf8))
        grid.setSelection(from: VtGridPoint(column: 6, row: 0), to: VtGridPoint(column: 10, row: 0))
        #expect(grid.selectedText() == "world")

        grid.selectAll()
        #expect(grid.selectedText() == "hello world\nsecond line")

        grid.clearSelection()
        #expect(grid.selectedText() == nil)
    }

    @Test func supportsWordSelection() throws {
        let grid = try TerminalVtGrid(columns: 30, lines: 3)
        grid.write(Array("build failed: retry_now".utf8))
        grid.selectWord(at: VtGridPoint(column: 8, row: 0))
        #expect(grid.selectedText() == "failed")
    }

    @Test func reportsCursorPositionAndAppliesANSI16Palette() throws {
        let ansi = (0..<16).map { VtRGB(r: UInt8($0 * 10), g: 120, b: 200) }
        let palette = VtPalette(
            foreground: VtRGB(r: 240, g: 240, b: 240),
            background: VtRGB(r: 20, g: 20, b: 20),
            cursor: VtRGB(r: 100, g: 180, b: 255),
            ansi16: ansi
        )
        let grid = try TerminalVtGrid(columns: 20, lines: 4, palette: palette)
        grid.write(Array("\u{1B}[32mG\u{1B}[0mhi".utf8))

        let frame = try grid.frameSnapshot()
        #expect(frame.rows[0][0].foreground == VtRGB(r: 20, g: 120, b: 200))
        #expect(frame.cursor?.column == 3)
        #expect(frame.cursor?.row == 0)
    }

    @Test func searchesAcrossScrollbackAndCyclesMatches() throws {
        let grid = try TerminalVtGrid(columns: 24, lines: 3)
        var stream = DisplayOnlyANSIStream()
        let raw = "first Error here\nline 2\nline 3\nline 4\nsecond error there\nline 6"
        grid.write(stream.filter(Data(raw.utf8), complete: true))

        // Search is case-insensitive ASCII and orders matches newest -> oldest.
        let initial = grid.search(for: "error")
        #expect(initial.total == 2)
        #expect(initial.selectedIndex == 0)

        let visible = grid.visibleSearchMatches()
        #expect(visible.contains(where: { $0.isSelected }))

        // Next moves toward older match (scrolls up to row with "first Error").
        let next = grid.searchNext()
        #expect(next.selectedIndex == 1)
        #expect(!grid.scrollbar().isAtBottom)

        // Previous moves back toward newest match.
        let prev = grid.searchPrevious()
        #expect(prev.selectedIndex == 0)

        // Clearing removes highlights and resets state.
        grid.clearSearch()
        #expect(grid.currentSearchState() == .empty)
        #expect(grid.visibleSearchMatches().isEmpty)
    }

    @Test func resetClearsContentAndScrollback() throws {
        let grid = try TerminalVtGrid(columns: 16, lines: 3)
        grid.write(Array("one\r\ntwo\r\nthree\r\nfour".utf8))
        grid.reset()
        let frame = try grid.snapshot()
        #expect(frame.allSatisfy { text(of: $0).isEmpty })
        #expect(!grid.scrollbar().isScrollable)
    }

    @Test @MainActor func paletteUsesMicaThemeOverrides() {
        let theme = MicaTheme(dark: true, overrides: [
            "bg": "#112233",
            "textPrimary": "#EEEEEE",
            "cursor": "#ABCDEF",
            "errorText": "#CC2233",
            "toolText": "#22AA44",
            "warningText": "#DDAA11",
            "borderAccent": "#3366FF",
            "subagentText": "#BB44CC",
            "reviewText": "#22BBBB",
            "textMuted": "#888888",
        ])
        let palette = TerminalVtView.palette(from: theme)
        #expect(palette.background == VtRGB(r: 0x11, g: 0x22, b: 0x33))
        #expect(palette.foreground == VtRGB(r: 0xEE, g: 0xEE, b: 0xEE))
        #expect(palette.cursor == VtRGB(r: 0xAB, g: 0xCD, b: 0xEF))
        let ansi = palette.ansi16
        #expect(ansi?.count == 16)
        #expect(ansi?[1] == VtRGB(r: 0xCC, g: 0x22, b: 0x33))
        #expect(ansi?[2] == VtRGB(r: 0x22, g: 0xAA, b: 0x44))
        #expect(ansi?[3] == VtRGB(r: 0xDD, g: 0xAA, b: 0x11))
        #expect(ansi?[4] == VtRGB(r: 0x33, g: 0x66, b: 0xFF))
        #expect(ansi?[5] == VtRGB(r: 0xBB, g: 0x44, b: 0xCC))
        #expect(ansi?[6] == VtRGB(r: 0x22, g: 0xBB, b: 0xBB))
        #expect(ansi?[8] == VtRGB(r: 0x88, g: 0x88, b: 0x88))
        #expect(ansi?[15] == VtRGB(r: 0xEE, g: 0xEE, b: 0xEE))
    }

    @Test func encodesAndAnswersColorSchemeQueries() throws {
        #expect(String(decoding: TerminalVtGrid.encodeColorSchemeReport(dark: true), as: UTF8.self) == "\u{1B}[?997;1n")
        #expect(String(decoding: TerminalVtGrid.encodeColorSchemeReport(dark: false), as: UTF8.self) == "\u{1B}[?997;2n")

        let grid = try TerminalVtGrid(columns: 16, lines: 3)
        var replies: [String] = []
        grid.enableInteractiveEffects(
            onWritePty: { replies.append(String(decoding: $0, as: UTF8.self)) },
            onTitleChanged: { _ in },
            onPwdChanged: { _ in },
            onBell: {}
        )
        grid.setColorScheme(dark: true)
        grid.write(Array("\u{1B}[?996n".utf8))
        grid.setColorScheme(dark: false)
        grid.write(Array("\u{1B}[?996n".utf8))
        grid.disableInteractiveEffects()
        #expect(replies == ["\u{1B}[?997;1n", "\u{1B}[?997;2n"])
    }
}
