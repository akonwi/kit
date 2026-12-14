import SwiftUI

/// What an app supplies for conversation views besides its theme: the images
/// it draws for their icons and how it scrolls content. Each app sets it once
/// where it sets its theme.
public struct ConversationChrome: Sendable {
    private let icon: @MainActor @Sendable (ConversationIcon) -> Image
    private let scroll: @MainActor @Sendable (AnyView) -> AnyView
    private let verticalScroll: @MainActor @Sendable (AnyView) -> AnyView

    /// - Parameters:
    ///   - icon: The image for an icon, drawn as a template.
    ///   - horizontalScroll: The content in a view that scrolls sideways.
    ///   - verticalScroll: The content in a view that scrolls up and down.
    public init(icon: @escaping @MainActor @Sendable (ConversationIcon) -> Image,
                horizontalScroll: @escaping @MainActor @Sendable (AnyView) -> AnyView,
                verticalScroll: @escaping @MainActor @Sendable (AnyView) -> AnyView = { content in
                    AnyView(ScrollView(.vertical) { content })
                }) {
        self.icon = icon
        self.scroll = horizontalScroll
        self.verticalScroll = verticalScroll
    }

    @MainActor func image(_ icon: ConversationIcon) -> Image { self.icon(icon) }

    @MainActor func scrollHorizontally(_ content: some View) -> AnyView { scroll(AnyView(content)) }

    @MainActor func scrollVertically(_ content: some View) -> AnyView { verticalScroll(AnyView(content)) }

    /// The asset catalog's icons and SwiftUI's scroll views.
    public static let system = ConversationChrome(
        icon: { $0.image },
        horizontalScroll: { content in AnyView(ScrollView(.horizontal) { content }) })
}

extension EnvironmentValues {
    /// The icons and scrolling conversation views draw with.
    @Entry public var conversationChrome: ConversationChrome = .system
}

/// A Phosphor icon in a square box of `size` points, colored by the
/// foreground style. Without a label it's decorative and hidden from
/// accessibility; an icon that is the only sign of something, such as a
/// task being done, says what it means.
struct ConversationIconView: View {
    @Environment(\.conversationChrome) private var chrome
    let icon: ConversationIcon
    let size: CGFloat
    let label: String?

    init(_ icon: ConversationIcon, size: CGFloat, label: String? = nil) {
        self.icon = icon
        self.size = size
        self.label = label
    }

    var body: some View {
        let image = chrome.image(icon).renderingMode(.template).resizable().interpolation(.high)
            .frame(width: size, height: size)
        if let label {
            image.accessibilityLabel(label)
        } else {
            image.accessibilityHidden(true)
        }
    }
}
