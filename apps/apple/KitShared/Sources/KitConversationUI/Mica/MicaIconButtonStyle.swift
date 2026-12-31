import SwiftUI

/// A quiet header action. Keep a full touch target around the phone glyph
/// without pushing the title down or changing its available width.
struct MicaIconButtonStyle: ButtonStyle {
    @Environment(\.conversationTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(hovering && enabled ? theme.text : theme.muted)
            #if os(macOS)
            .frame(width: 24, height: 24)
            .onHover { hovering = $0 }
            #else
            .frame(width: 44, height: 44)
            #endif
            .contentShape(Rectangle())
            .background {
                if enabled && (hovering || configuration.isPressed) {
                    Circle().fill(theme.hover)
                }
            }
            .opacity(enabled ? 1 : 0.45)
    }
}
