import SwiftUI

/// The colors and type conversation views draw with. Each app fills it from
/// its own theme and puts it in the environment, so a shared view looks like
/// the app it's in.
public struct ConversationTheme: Sendable {
    public var surface: Color
    public var raised: Color
    public var hover: Color
    public var border: Color
    public var strongBorder: Color
    public var text: Color
    public var muted: Color
    public var accent: Color
    public var success: Color
    public var warning: Color
    public var danger: Color
    /// The fill of a panel over the conversation, such as the interaction
    /// dock.
    public var panel: Color
    /// Whether the theme is dark, for an app whose theme can differ from the
    /// system's appearance, or nil to follow the color scheme.
    public var dark: Bool?
    private let makeFont: @MainActor @Sendable (CGFloat, Font.Weight, Font.Design) -> Font
    private let makeCapHeight: @MainActor @Sendable (CGFloat, Font.Weight) -> CGFloat

    public init(surface: Color, raised: Color, hover: Color, border: Color, strongBorder: Color,
                text: Color, muted: Color, accent: Color, success: Color, warning: Color, danger: Color,
                panel: Color? = nil, dark: Bool? = nil,
                font: @escaping @MainActor @Sendable (CGFloat, Font.Weight, Font.Design) -> Font,
                capHeight: (@MainActor @Sendable (CGFloat, Font.Weight) -> CGFloat)? = nil) {
        self.surface = surface
        self.raised = raised
        self.hover = hover
        self.border = border
        self.strongBorder = strongBorder
        self.text = text
        self.muted = muted
        self.accent = accent
        self.success = success
        self.warning = warning
        self.danger = danger
        self.panel = panel ?? surface
        self.dark = dark
        self.makeFont = font
        // The system font's capitals are about 0.7 of its size.
        self.makeCapHeight = capHeight ?? { size, _ in (size * 0.7).rounded() }
    }

    /// The fill of a fence card over the conversation, as one opaque color
    /// for what's drawn to match it.
    public static func card(surface: Color, text: Color) -> Color {
        surface.mix(with: text, by: 0.04, in: .device)
    }

    /// The app's interface font at `size`, or its monospaced font for the
    /// monospaced design.
    @MainActor public func font(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        makeFont(size, weight, design)
    }

    /// The height of the capitals of the app's interface font at `size`, for
    /// centering a mark on a line's capitals.
    @MainActor public func capHeight(size: CGFloat, weight: Font.Weight = .regular) -> CGFloat {
        makeCapHeight(size, weight)
    }

    /// The system's colors and fonts, for a view no app has themed.
    public static let system = ConversationTheme(
        surface: .clear, raised: .gray.opacity(0.06), hover: .gray.opacity(0.12),
        border: .gray.opacity(0.3), strongBorder: .gray.opacity(0.6),
        text: .primary, muted: .secondary, accent: .accentColor,
        success: .green, warning: .orange, danger: .red,
        font: { size, weight, design in .system(size: size, weight: weight, design: design) })
}

extension EnvironmentValues {
    /// The theme conversation views draw with.
    @Entry public var conversationTheme: ConversationTheme = .system
}
