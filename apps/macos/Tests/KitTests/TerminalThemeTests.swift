import KitTerminal
import Testing
@testable import Kit

struct TerminalThemeTests {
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
        let palette = TerminalTheme(theme).palette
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
}
