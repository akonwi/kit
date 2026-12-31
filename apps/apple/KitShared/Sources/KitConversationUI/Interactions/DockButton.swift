import SwiftUI

/// A request action. Keyboard handling stays on the focused Mac dock;
/// the key here is a hint, not a window-wide shortcut.
struct DockButton: View {
    @Environment(\.conversationTheme) private var theme
    let title: String
    let primary: Bool
    var key: String? = nil
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            #if os(macOS)
            HStack(spacing: 8) {
                if busy { KitSpinner() }
                Text(title)
                if let key {
                    Text(key)
                        .font(theme.font(size: 11, design: .monospaced))
                        .foregroundStyle(primary ? theme.surface.opacity(0.55) : theme.muted)
                }
            }
            #else
            ZStack {
                Text(title).opacity(busy ? 0 : 1)
                if busy { ProgressView().controlSize(.small).tint(primary ? theme.surface : theme.text) }
            }
            #endif
        }
        .buttonStyle(MicaActionStyle(kind: primary ? .primary : .secondary, busy: busy))
        .disabled(busy)
        #if os(iOS)
        .accessibilityLabel(title)
        #endif
    }
}
