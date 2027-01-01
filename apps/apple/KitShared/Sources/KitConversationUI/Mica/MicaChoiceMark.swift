import SwiftUI

/// Multi-select on either platform, or a single choice on iPhone.
struct MicaChoiceMark: View {
    @Environment(\.conversationTheme) private var theme
    let multiple: Bool
    let selected: Bool

    #if os(macOS)
    static let size: CGFloat = 14
    private let radius: CGFloat = 3
    private let stroke: CGFloat = 1
    private let opacity = 0.25
    #else
    static let size: CGFloat = 22
    private let radius: CGFloat = 6
    private let stroke: CGFloat = 1.5
    private let opacity = 0.30
    #endif

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: multiple ? radius : Self.size / 2, style: .circular)
        ZStack {
            if selected {
                shape.fill(theme.accent)
                if multiple {
                    #if os(macOS)
                    ConversationIconView(.check, size: 10).foregroundStyle(theme.surface)
                    #else
                    ConversationIconView(.check, size: 14).foregroundStyle(.white)
                    #endif
                } else {
                    Circle().fill(.white).frame(width: 8, height: 8)
                }
            } else {
                shape.strokeBorder(theme.text.opacity(opacity), lineWidth: stroke)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityHidden(true)
    }
}
