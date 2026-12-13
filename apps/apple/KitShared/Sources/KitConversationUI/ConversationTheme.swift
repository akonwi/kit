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
    /// Whether the theme is dark, for an app whose theme can differ from the
    /// system's appearance, or nil to follow the color scheme.
    public var dark: Bool?
    private let makeFont: @MainActor @Sendable (CGFloat, Font.Weight, Font.Design) -> Font

    public init(surface: Color, raised: Color, hover: Color, border: Color, strongBorder: Color,
                text: Color, muted: Color, accent: Color, success: Color, warning: Color, danger: Color,
                dark: Bool? = nil,
                font: @escaping @MainActor @Sendable (CGFloat, Font.Weight, Font.Design) -> Font) {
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
        self.dark = dark
        self.makeFont = font
    }

    /// The app's interface font at `size`, or its monospaced font for the
    /// monospaced design.
    @MainActor public func font(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        makeFont(size, weight, design)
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
