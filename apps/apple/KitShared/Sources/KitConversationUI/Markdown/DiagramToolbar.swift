import SwiftUI

/// A diagram's controls, in its card and where it's opened alone: zoom, fit,
/// annotate and open, in this order, then More when the diagram has other
/// actions. Where they don't all fit, Open stays and the rest move into More.
public struct DiagramToolbar<Extra: View>: View {
    @Environment(\.conversationTheme) private var theme
    private let annotating: Bool
    private let zoomOut: () -> Void
    private let zoomIn: () -> Void
    private let fit: () -> Void
    private let annotate: (() -> Void)?
    private let open: (() -> Void)?
    private let extra: Extra

    /// - Parameters:
    ///   - annotating: Whether a click picks a part to comment on.
    ///   - annotate: Starts or stops picking parts; nil offers no Annotate,
    ///     for a diagram outside a session that takes comments.
    ///   - open: Opens the diagram on its own; nil offers no Open.
    ///   - extra: Menu items for the diagram's other actions.
    public init(annotating: Bool = false, zoomOut: @escaping () -> Void, zoomIn: @escaping () -> Void,
                fit: @escaping () -> Void, annotate: (() -> Void)?, open: (() -> Void)?,
                @ViewBuilder extra: () -> Extra) {
        self.annotating = annotating
        self.zoomOut = zoomOut
        self.zoomIn = zoomIn
        self.fit = fit
        self.annotate = annotate
        self.open = open
        self.extra = extra()
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                button("Zoom out", .minus, action: zoomOut)
                button("Zoom in", .plus, action: zoomIn)
                Button(action: fit) { Text("Fit").font(theme.font(size: 12)) }
                    .buttonStyle(ToolStyle(selected: false, title: "Zoom to fit"))
                    .accessibilityLabel("Zoom to fit")
                if let annotate { button(annotateTitle, .chatCircle, selected: annotating, action: annotate) }
                openButton
                if Extra.self != EmptyView.self { more { extra } }
            }
            HStack(spacing: 0) {
                openButton
                more {
                    Button("Zoom Out", action: zoomOut)
                    Button("Zoom In", action: zoomIn)
                    Button("Zoom to Fit", action: fit)
                    if let annotate { Button(annotating ? "Stop Annotating" : "Annotate", action: annotate) }
                    if Extra.self != EmptyView.self {
                        Divider()
                        extra
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func more(@ViewBuilder _ items: () -> some View) -> some View {
        Menu(content: items) {
            ConversationIconView(.dotsThree, size: 15).foregroundStyle(theme.muted)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel("More diagram actions")
    }

    private var annotateTitle: String { annotating ? "Stop annotating the diagram" : "Annotate the diagram" }

    @ViewBuilder private var openButton: some View {
        if let open { button("Open diagram", .arrowsOutSimple, action: open).accessibilityIdentifier("mermaid-open") }
    }

    private func button(_ title: String, _ icon: ConversationIcon, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { ConversationIconView(icon, size: 15, label: title) }
            .buttonStyle(ToolStyle(selected: selected, title: title))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension DiagramToolbar where Extra == EmptyView {
    public init(annotating: Bool = false, zoomOut: @escaping () -> Void, zoomIn: @escaping () -> Void,
                fit: @escaping () -> Void, annotate: (() -> Void)?, open: (() -> Void)?) {
        self.init(annotating: annotating, zoomOut: zoomOut, zoomIn: zoomIn, fit: fit, annotate: annotate, open: open,
                  extra: { EmptyView() })
    }
}

/// A 44 pt target with a round fill under the pointer, or while it's on.
private struct ToolStyle: ButtonStyle {
    let selected: Bool
    let title: String

    func makeBody(configuration: Configuration) -> some View {
        Tool(configuration: configuration, selected: selected)
            #if os(macOS)
            .help(title)
            #endif
    }

    private struct Tool: View {
        @Environment(\.conversationTheme) private var theme
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        let configuration: Configuration
        let selected: Bool

        var body: some View {
            configuration.label
                .foregroundStyle(selected ? theme.accent : theme.muted)
                .frame(width: 32, height: 32)
                .background(theme.text.opacity(selected || configuration.isPressed ? 0.08 : hovering && enabled ? 0.05 : 0), in: Circle())
                .opacity(enabled ? 1 : 0.4)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}
