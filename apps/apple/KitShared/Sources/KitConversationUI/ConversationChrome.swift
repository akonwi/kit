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
        horizontalScroll: { content in AnyView(ShadedScrollView { content }) })
}

/// Content that scrolls sideways, with a shadow at each edge that has more
/// past it. The shadow shows even where the edge falls in a gap between
/// columns and nothing looks cut off.
private struct ShadedScrollView<Content: View>: View {
    @Environment(\.conversationTheme) private var theme
    @State private var hidden = HiddenEdges()
    @ViewBuilder let content: Content

    private struct HiddenEdges: Equatable {
        var leading = false
        var trailing = false
    }

    var body: some View {
        ScrollView(.horizontal) { content }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: HiddenEdges.self) { scroll in
                HiddenEdges(leading: scroll.visibleRect.minX > 1, trailing: scroll.visibleRect.maxX < scroll.contentSize.width - 1)
            } action: { hidden = $1 }
            .overlay(alignment: .leading) { shadow(from: .leading, to: .trailing).opacity(hidden.leading ? 1 : 0) }
            .overlay(alignment: .trailing) { shadow(from: .trailing, to: .leading).opacity(hidden.trailing ? 1 : 0) }
            .animation(.easeOut(duration: 0.15), value: hidden)
    }

    private func shadow(from edge: UnitPoint, to inside: UnitPoint) -> some View {
        LinearGradient(colors: [theme.text.opacity(0.13), theme.text.opacity(0)], startPoint: edge, endPoint: inside)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.25),
                                         .init(color: .black, location: 0.75), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: 14)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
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
