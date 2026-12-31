import SwiftUI

/// The mark after a tab or participant name when a request is out of sight.
public struct MicaWaitingDot: View {
    #if os(macOS)
    private let size: CGFloat = 7
    #else
    private let size: CGFloat = 8
    #endif

    @Environment(\.conversationTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    private let tint: Color?

    public init(tint: Color? = nil) { self.tint = tint }

    /// Mica's color-warn fill, distinct from the higher contrast warning text.
    public static func fill(dark: Bool) -> Color {
        dark ? Color(.sRGB, red: 1, green: 135/255, blue: 57/255)
             : Color(.sRGB, red: 1, green: 142/255, blue: 65/255)
    }

    public var body: some View {
        Circle().fill(tint ?? Self.fill(dark: theme.dark ?? (scheme == .dark)))
            .frame(width: size, height: size)
            .accessibilityLabel("Waiting for you")
    }
}
