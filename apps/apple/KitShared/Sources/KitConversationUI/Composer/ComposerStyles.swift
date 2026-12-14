import SwiftUI

#if os(macOS)
/// The composer's 22 pt text buttons: plain, or bordered for the one that
/// acts at once.
struct TrayButtonStyle: ButtonStyle {
    var bordered = false

    func makeBody(configuration: Configuration) -> some View {
        Label(configuration: configuration, bordered: bordered)
    }

    private struct Label: View {
        @Environment(\.conversationTheme) private var theme
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        let configuration: Configuration
        let bordered: Bool

        var body: some View {
            configuration.label
                .font(theme.font(size: 12))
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
#endif

#if os(iOS)
extension View {
    /// Liquid Glass in `shape` on iOS 26, and a material before it.
    @ViewBuilder func conversationGlass(in shape: some Shape) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }
}
#endif
