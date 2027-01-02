import AppKit
import KitTerminal
import SwiftUI

extension TerminalTheme {
    init(_ theme: MicaTheme) {
        self.init(dark: theme.dark, text: theme.text, surface: theme.surface, accent: theme.accent,
                  muted: theme.muted, palette: Self.palette(from: theme))
    }

    private static func palette(from theme: MicaTheme) -> VtPalette {
        VtPalette(
            foreground: rgb(NSColor(theme.text), fallback: VtRGB(r: 230, g: 230, b: 230)),
            background: rgb(NSColor(theme.surface), fallback: VtRGB(r: 24, g: 24, b: 24)),
            cursor: rgb(NSColor(theme.token("cursor", fallback: theme.text)), fallback: VtRGB(r: 230, g: 230, b: 230)),
            ansi16: ansi16(from: theme)
        )
    }

    /// Derives the 16-color ANSI palette directly from the active `MicaTheme`
    /// so custom `~/.kit/themes/` overrides apply consistently inside terminal tabs.
    private static func ansi16(from theme: MicaTheme) -> [VtRGB] {
        let dark = theme.dark
        let black = dark ? theme.hover : theme.text
        let red = theme.danger
        let green = theme.success
        let yellow = theme.warning
        let blue = theme.accent
        let magenta = theme.token(
            "subagentText",
            fallback: theme.syntax("keyword", fallback: MicaTheme.oklch(dark ? 0.78 : 0.46, 0.16, 315))
        )
        let cyan = theme.token(
            "reviewText",
            fallback: theme.syntax("type", fallback: MicaTheme.oklch(dark ? 0.79 : 0.45, 0.13, 200))
        )
        let white = dark
            ? theme.text.mix(with: theme.surface, by: 0.15)
            : theme.muted.mix(with: theme.surface, by: 0.15)

        func brighten(_ color: Color) -> Color {
            color.mix(with: dark ? .white : theme.text, by: 0.22)
        }

        let colors: [Color] = [
            black, red, green, yellow, blue, magenta, cyan, white,
            theme.muted,
            brighten(red), brighten(green), brighten(yellow),
            brighten(blue), brighten(magenta), brighten(cyan),
            theme.text,
        ]
        return colors.map { rgb(NSColor($0), fallback: VtRGB(r: 200, g: 200, b: 200)) }
    }

    private static func rgb(_ color: NSColor, fallback: VtRGB) -> VtRGB {
        guard let converted = color.usingColorSpace(.sRGB) else { return fallback }
        return VtRGB(
            r: UInt8(clamping: Int(round(converted.redComponent * 255))),
            g: UInt8(clamping: Int(round(converted.greenComponent * 255))),
            b: UInt8(clamping: Int(round(converted.blueComponent * 255)))
        )
    }
}
