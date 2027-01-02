import SwiftUI

/// A panel's backing (ADR 0105): Liquid Glass under the theme's own colour
/// while it floats over content, or the same colour, solid.
enum PanelBacking: Equatable {
    case glass
    case solid
    /// Solid with a stronger edge, for Increase Contrast.
    case contrast

    static let cornerRadius: CGFloat = 16
    /// How much of the theme colour covers the glass. More than the window
    /// frame's half: a page or code moves behind a panel's words.
    static let tint = 0.7

    /// A docked panel has nothing behind it, so it's never glass.
    static func choose(floating: Bool, enabled: Bool, reduceTransparency: Bool, increaseContrast: Bool,
                       available: Bool = WindowGlass.available) -> PanelBacking {
        if increaseContrast { return .contrast }
        return floating && WindowGlass.active(enabled: enabled, reduceTransparency: reduceTransparency, available: available)
            ? .glass : .solid
    }
}

private struct PanelCard<Outline: InsettableShape>: ViewModifier {
    @AppStorage(WindowGlass.storageKey) private var enabled = WindowGlass.defaultValue
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let theme: MicaTheme
    let shape: Outline
    let floating: Bool

    func body(content: Content) -> some View {
        let fill = theme.dark ? theme.raised : theme.surface
        let backing = PanelBacking.choose(floating: floating, enabled: enabled, reduceTransparency: reduceTransparency,
                                          increaseContrast: contrast == .increased)
        content
            .background {
                if #available(macOS 26, *), backing == .glass {
                    // The colour lies over the glass: as the glass's own tint it greys.
                    ZStack {
                        Color.clear.glassEffect(.regular, in: shape)
                        shape.fill(fill.opacity(PanelBacking.tint))
                    }
                } else {
                    shape.fill(fill)
                }
            }
            .overlay {
                if backing != .glass {
                    shape.strokeBorder(backing == .contrast ? theme.strongBorder : theme.border,
                                       lineWidth: backing == .contrast ? 1 : 0.5)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    /// The backing of a control that floats over content: glass where the
    /// window's frame can be, and solid otherwise.
    func glassPanel(_ theme: MicaTheme) -> some View {
        modifier(PanelCard(theme: theme, shape: RoundedRectangle(cornerRadius: PanelBacking.cornerRadius, style: .continuous),
                           floating: true))
    }

    /// The same panel for a control with its own space in the layout, where
    /// glass would have nothing behind it.
    func solidPanel(_ theme: MicaTheme) -> some View {
        modifier(PanelCard(theme: theme, shape: RoundedRectangle(cornerRadius: PanelBacking.cornerRadius, style: .continuous),
                           floating: false))
    }

    /// A panel in an `AnchoredPopover`, whose window is outside the session's
    /// view tree and draws the panel's shadow.
    func glassPopover(_ theme: MicaTheme) -> some View {
        glassPanel(theme)
            .environment(\.mica, theme)
            .preferredColorScheme(theme.dark ? .dark : .light)
    }
}
