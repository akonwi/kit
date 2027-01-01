import SwiftUI

extension View {
    /// The field owns editing, hit testing and its text insets. Focus only
    /// paints, so moving between the composer and a request can't move either.
    public func micaFieldSurface(focused: Bool, focusColor: Color? = nil) -> some View {
        modifier(MicaFieldSurface(focused: focused, focusColor: focusColor))
    }
}

private struct MicaFieldSurface: ViewModifier {
    @Environment(\.conversationTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    let focused: Bool
    let focusColor: Color?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let ink = focusColor ?? theme.accent
        let active = focused && enabled
        let dark = theme.dark ?? (scheme == .dark)
        content
            #if os(macOS)
            .frame(height: 36)
            #else
            .frame(minHeight: 44)
            #endif
            .background(dark ? theme.surface.mix(with: theme.text, by: 0.095) : theme.surface, in: shape)
            .overlay {
                shape.strokeBorder(active ? ink : theme.border)
                if active { shape.inset(by: -3).strokeBorder(ink.opacity(0.25), lineWidth: 3) }
            }
            .opacity(enabled ? 1 : 0.4)
    }
}
