import KitTerminal

extension TerminalTheme {
    /// Dark colors for tests that don't look at them.
    static let test = TerminalTheme(dark: true, text: .white, surface: .black, accent: .blue, muted: .gray,
        palette: VtPalette(foreground: VtRGB(r: 230, g: 230, b: 230), background: VtRGB(r: 24, g: 24, b: 24),
                           cursor: VtRGB(r: 230, g: 230, b: 230)))
}
