import SwiftUI

/// The colors a terminal draws with. The app makes one from its own theme.
public struct TerminalTheme: Equatable, Sendable {
    public var dark: Bool
    public var text: Color
    public var surface: Color
    public var accent: Color
    public var muted: Color
    public var palette: VtPalette

    public init(dark: Bool, text: Color, surface: Color, accent: Color, muted: Color, palette: VtPalette) {
        self.dark = dark
        self.text = text
        self.surface = surface
        self.accent = accent
        self.muted = muted
        self.palette = palette
    }
}
