import SwiftUI

/// Compact on the Mac, a flexible touch target on iPhone. The host supplies
/// both the ink and its contrasting surface, even in a custom theme.
public struct MicaActionStyle: ButtonStyle {
    public enum Kind { case primary, secondary, plain }
    let kind: Kind
    let busy: Bool

    public init(kind: Kind, busy: Bool = false) {
        self.kind = kind
        self.busy = busy
    }

    public func makeBody(configuration: Configuration) -> some View {
        Action(configuration: configuration, kind: kind, busy: busy)
    }

    private struct Action: View {
        @Environment(\.conversationTheme) private var theme
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorScheme) private var scheme
        @State private var hovering = false
        #if os(iOS)
        @ScaledMetric(relativeTo: .body) private var labelSize = 17.0
        #endif
        let configuration: Configuration
        let kind: Kind
        let busy: Bool

        var body: some View {
            configuration.label
                #if os(macOS)
                .font(theme.font(size: 13, weight: .medium))
                .lineLimit(1)
                // Center the label and key on the optical baseline of the 32 pt control.
                .offset(y: 0.5)
                .padding(.horizontal, kind == .plain ? 6 : 10)
                .frame(height: 32)
                #else
                .font(theme.font(size: labelSize, weight: .semibold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 48)
                #endif
                .foregroundStyle(kind == .primary ? theme.surface : kind == .plain ? theme.muted : theme.text)
                .background(fill, in: Capsule())
                #if os(iOS)
                .overlay {
                    if kind == .secondary { Capsule().strokeBorder(theme.border, lineWidth: 0.5) }
                }
                #endif
                .contentShape(Capsule())
                .opacity(enabled || busy ? 1 : 0.45)
                #if os(macOS)
                .onHover { hovering = $0 }
                #endif
        }

        private var fill: Color {
            let pressed = enabled && configuration.isPressed
            let hovered = enabled && hovering
            switch kind {
            case .primary:
                return theme.text.opacity(pressed ? 0.84 : hovered ? 0.92 : 1)
            case .secondary:
                #if os(macOS)
                return ink(pressed ? .secondaryPress : hovered ? .secondaryHover : .secondary)
                #else
                return theme.text.opacity(pressed ? 0.12 : 0.06)
                #endif
            case .plain:
                #if os(macOS)
                return pressed ? ink(.press) : hovered ? ink(.hover) : .clear
                #else
                return pressed ? theme.hover : .clear
                #endif
            }
        }

        #if os(macOS)
        private func ink(_ fill: InkFill) -> Color {
            theme.text.opacity(fill.opacity(dark: theme.dark ?? (scheme == .dark)))
        }
        #endif
    }
}
