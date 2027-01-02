import KitConversationUI
import SwiftUI

/// Mica's default OKLCH roles, resolved into sRGB for the native client.
/// Spacing follows the 4 / 8 / 12 / 16 / 24 / 40 scale; corners soften at interactive surface boundaries.
struct MicaTheme: Equatable {
    var dark: Bool
    var overrides: [String: String] = [:]
    var syntaxOverrides: [String: String] = [:]
    var surface: Color { token("bg", fallback: neutral(1, 0.14)) }
    var raised: Color { token("bgSurface", fallback: neutral(0.973, 0.17)) }
    var hover: Color { token("bgMuted", fallback: neutral(0.952, 0.20)) }
    /// The fill of a code, figure or diagram card, as one opaque color.
    var card: Color { ConversationTheme.card(surface: surface, text: text) }
    /// The window frame behind tiles: session tabs and the session bar.
    var frame: Color { raised.mix(with: hover, by: 0.7) }
    var frameHover: Color { hover.mix(with: border, by: 0.3) }
    var border: Color { token("borderDefault", fallback: neutral(0.89, 0.30)) }
    var strongBorder: Color { token("borderFocused", fallback: neutral(0.74, 0.46)) }
    var text: Color { token("textPrimary", fallback: neutral(0.18, 0.96)) }
    var muted: Color { token("textMuted", fallback: neutral(0.44, 0.71)) }
    var accent: Color { token("borderAccent", fallback: token("borderFocused", fallback: Self.oklch(dark ? 0.70 : 0.55, 0.21, 263))) }
    var focusBorder: Color { token("borderFocused", fallback: accent) }
    var success: Color { token("toolText", fallback: Self.oklch(dark ? 0.80 : 0.44, 0.162, 150)) }
    var warning: Color { token("warningText", fallback: Self.oklch(dark ? 0.80 : 0.42, 0.162, 48)) }
    var danger: Color { token("errorText", fallback: Self.oklch(dark ? 0.80 : 0.44, 0.162, 25)) }

    /// A control's fill, on glass or a solid surface.
    func ink(_ fill: InkFill) -> Color { text.opacity(fill.opacity(dark: dark)) }

    private func neutral(_ light: Double, _ dark: Double) -> Color {
        Self.oklch(self.dark ? dark : light, 0, 263)
    }

    static func oklch(_ l: Double, _ c: Double, _ h: Double) -> Color {
        let a = c * cos(h * .pi / 180), b = c * sin(h * .pi / 180)
        let ll = pow(l + 0.3963377774 * a + 0.2158037573 * b, 3)
        let mm = pow(l - 0.1055613458 * a - 0.0638541728 * b, 3)
        let ss = pow(l - 0.0894841775 * a - 1.2914855480 * b, 3)
        func channel(_ v: Double) -> Double {
            min(1, max(0, v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055))
        }
        return Color(.sRGB,
                     red: channel(4.0767416621 * ll - 3.3077115913 * mm + 0.2309699292 * ss),
                     green: channel(-1.2684380046 * ll + 2.6097574011 * mm - 0.3413193965 * ss),
                     blue: channel(-0.0041960863 * ll - 0.7034186147 * mm + 1.7076147010 * ss))
    }
}

private struct MicaThemeKey: EnvironmentKey {
    static let defaultValue = MicaTheme(dark: false)
}

extension EnvironmentValues {
    /// The Mica theme. Setting it also themes shared conversation views.
    var mica: MicaTheme {
        get { self[MicaThemeKey.self] }
        set {
            self[MicaThemeKey.self] = newValue
            conversationTheme = newValue.conversation
            conversationChrome = MicaTheme.chrome
        }
    }
}

extension MicaTheme {
    /// The theme shared conversation views draw with: these colors and the
    /// fonts chosen in Settings.
    var conversation: ConversationTheme {
        ConversationTheme(surface: surface, raised: raised, hover: hover, border: border,
                          strongBorder: strongBorder, text: text, muted: muted, accent: accent,
                          success: success, warning: warning, danger: danger, panel: frame, dark: dark,
                          font: { size, weight, design in .kit(size: size, weight: weight, design: design) },
                          capHeight: { size, weight in Typography.shared.font(size: size, weight: NSFont.Weight(kit: weight)).capHeight })
    }

    /// The Mac's icons and scroll bars in shared conversation views.
    static let chrome = ConversationChrome(
        icon: { icon in Icon(rawValue: icon.rawValue).map { Image($0) } ?? icon.image },
        horizontalScroll: { content in AnyView(KitScrollView(.horizontal) { content }) },
        verticalScroll: { content in AnyView(KitScrollView(.vertical) { content }) })
}

struct MicaButtonStyle: ButtonStyle {
    @Environment(\.mica) private var theme
    @Environment(\.isEnabled) private var enabled
    var primary = false
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.kit(size: 12, weight: .medium))
            .padding(.horizontal, compact ? 10 : 14)
            .frame(height: compact ? 28 : 36)
            .foregroundStyle(primary ? theme.surface : theme.text)
            .background(primary ? theme.text.opacity(configuration.isPressed ? 0.8 : 1) : (configuration.isPressed ? theme.hover : theme.raised))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(primary ? theme.text : theme.border, lineWidth: 1))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.45)
    }
}

/// A plain button whose label sits on a `bgMuted` fill under the pointer or
/// while pressed, for small actions in transcript content such as a code
/// card's Copy. The fill only paints: it reaches `outset` past what the
/// label draws, and the label's size never changes.
struct HoverFillButtonStyle: ButtonStyle {
    /// How far the label's hit area reaches past what it draws, as an
    /// `IconButtonLabel`'s margin does; the fill follows what it draws.
    var margin: CGFloat = 0
    /// How far the fill reaches past what the label draws.
    var outset = CGSize(width: 4, height: 2)
    var cornerRadius: CGFloat = 3
    /// Keeps the fill while a toggle is on, as well as under the pointer.
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        Tracked(configuration: configuration, margin: margin, outset: outset, cornerRadius: cornerRadius, selected: selected)
    }

    private struct Tracked: View {
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        let configuration: Configuration
        let margin: CGFloat
        let outset: CGSize
        let cornerRadius: CGFloat
        let selected: Bool

        var body: some View {
            HoverFillLabel(highlighted: enabled && (selected || hovering || configuration.isPressed), margin: margin, outset: outset,
                           cornerRadius: cornerRadius) {
                configuration.label
            }
            .onHover { hovering = $0 }
        }
    }
}

/// A small plain control on a panel: clear at rest, with the ink fills
/// under the pointer, while pressed, and while it's the current one.
struct InkButtonStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        Tracked(configuration: configuration, selected: selected)
    }

    private struct Tracked: View {
        @Environment(\.mica) private var theme
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        let configuration: Configuration
        let selected: Bool

        var body: some View {
            configuration.label
                .background(fill, in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }

        private var fill: Color {
            if selected { return theme.ink(.selection) }
            guard enabled else { return .clear }
            return configuration.isPressed ? theme.ink(.press) : hovering ? theme.ink(.hover) : .clear
        }
    }
}

/// A label on the fill `HoverFillButtonStyle` shows while `highlighted`.
struct HoverFillLabel<Content: View>: View {
    @Environment(\.mica) private var theme
    let highlighted: Bool
    var margin: CGFloat = 0
    var outset = CGSize(width: 4, height: 2)
    var cornerRadius: CGFloat = 3
    @ViewBuilder let content: Content

    var body: some View {
        content.background {
            RoundedRectangle(cornerRadius: cornerRadius).fill(highlighted ? theme.hover : .clear)
                .padding(.horizontal, margin - outset.width).padding(.vertical, margin - outset.height)
        }
    }
}

/// A 22 pt text button for actions inside cards: toasts, the activity card,
/// and the queued tray. The bordered form marks the card's main action.
struct SmallButtonStyle: ButtonStyle {
    var bordered = false

    func makeBody(configuration: Configuration) -> some View {
        Label(configuration: configuration, bordered: bordered)
    }

    private struct Label: View {
        @Environment(\.mica) private var theme
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        let configuration: Configuration
        let bordered: Bool

        var body: some View {
            configuration.label
                .font(.kit(size: 12))
                .foregroundStyle(theme.text).lineLimit(1)
                .padding(.horizontal, 8).frame(height: 22)
                .background(hovering || configuration.isPressed ? theme.hover : .clear,
                            in: RoundedRectangle(cornerRadius: 3))
                .overlay {
                    if bordered { RoundedRectangle(cornerRadius: 3).strokeBorder(theme.border) }
                }
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.45)
                .onHover { hovering = enabled && $0 }
        }
    }
}

struct Rule: View {
    @Environment(\.mica) private var theme
    var body: some View { Rectangle().fill(theme.border).frame(height: 1) }
}

struct MetaLabel: View {
    @Environment(\.mica) private var theme
    let text: String
    var body: some View {
        Text(text).font(.kit(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(theme.muted).tracking(1)
    }
}
