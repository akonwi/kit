import SwiftUI

/// What an app supplies for conversation views besides its theme: the images
/// it draws for their icons and how it scrolls content sideways. Each app
/// sets it once where it sets its theme.
public struct ConversationChrome: Sendable {
    private let icon: @MainActor @Sendable (ConversationIcon) -> Image
    private let scroll: @MainActor @Sendable (AnyView) -> AnyView

    /// - Parameters:
    ///   - icon: The image for an icon, drawn as a template.
    ///   - horizontalScroll: The content in a view that scrolls sideways.
    public init(icon: @escaping @MainActor @Sendable (ConversationIcon) -> Image,
                horizontalScroll: @escaping @MainActor @Sendable (AnyView) -> AnyView) {
        self.icon = icon
        self.scroll = horizontalScroll
    }

    @MainActor func image(_ icon: ConversationIcon) -> Image { self.icon(icon) }

    @MainActor func scrollHorizontally(_ content: some View) -> AnyView { scroll(AnyView(content)) }

    /// The asset catalog's icons and SwiftUI's scroll view.
    public static let system = ConversationChrome(
        icon: { $0.image },
        horizontalScroll: { AnyView(ScrollView(.horizontal) { $0 }) })
}

extension EnvironmentValues {
    /// The icons and scrolling conversation views draw with.
    @Entry public var conversationChrome: ConversationChrome = .system
}

/// A Phosphor icon in a square box of `size` points, colored by the
/// foreground style. It's decorative, so it's hidden from accessibility.
struct ConversationIconView: View {
    @Environment(\.conversationChrome) private var chrome
    let icon: ConversationIcon
    let size: CGFloat

    init(_ icon: ConversationIcon, size: CGFloat) {
        self.icon = icon
        self.size = size
    }

    var body: some View {
        chrome.image(icon).renderingMode(.template).resizable().interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
