import SwiftUI

/// The card code, figures and diagrams sit in: a quiet fill with a header
/// naming what it holds, and its controls at the header's end. Copy shows
/// under the pointer or with keyboard focus; its space is always kept, and
/// touch finds it in the card's long-press menu.
public struct MarkdownFence<Accessory: View, Content: View>: View {
    @Environment(\.conversationTheme) private var theme
    private let title: String
    private let copyTitle: String
    private let copy: (() -> Void)?
    private let wrap: Binding<Bool>?
    private let accessory: Accessory
    private let content: Content
    @State private var hovering = false
    @State private var copied = false
    @FocusState private var focused: Bool

    /// The header's height, which holds a full touch target.
    public static var headerHeight: CGFloat { 44 }

    /// - Parameters:
    ///   - title: Names the content. With no title or controls, the card
    ///     has no header.
    ///   - copyTitle: What the copy action is called.
    ///   - copy: Copies the card's source; nil offers no copy.
    ///   - wrap: Whether long lines wrap; nil offers no Wrap button.
    ///   - accessory: The content's own controls, before Wrap and Copy.
    public init(title: String, copyTitle: String = "Copy", copy: (() -> Void)?, wrap: Binding<Bool>? = nil,
                @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.copyTitle = copyTitle
        self.copy = copy
        self.wrap = wrap
        self.accessory = accessory()
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if hasHeader {
                HStack(spacing: 0) {
                    Text(title)
                        .font(theme.font(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.muted)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    accessory
                    if let wrap { WrapButton(wraps: wrap) }
                    copyButton.frame(width: 44, height: 44)
                }
                .padding(.leading, 14).padding(.trailing, 2)
                .frame(height: Self.headerHeight)
            }
            content
        }
        .padding(.top, hasHeader ? 0 : 6).padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.text.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .onHover { hovering = $0 }
        .onChange(of: revealed) { if !revealed { copied = false } }
        #if os(iOS)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 12))
        .contextMenu {
            if let copy { Button(copyTitle, systemImage: "doc.on.doc", action: copy) }
        }
        #endif
    }

    private var hasHeader: Bool { !title.isEmpty || wrap != nil || Accessory.self != EmptyView.self }
    private var revealed: Bool { hovering || focused }

    @ViewBuilder private var copyButton: some View {
        if let copy {
            Button {
                copy()
                copied = true
            } label: {
                // Only the icon hides, so VoiceOver still finds the button.
                ConversationIconView(copied ? .check : .copy, size: 15)
                    .foregroundStyle(theme.muted)
                    .opacity(revealed ? 1 : 0)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .accessibilityLabel(copied ? "Copied" : copyTitle)
            #if os(macOS)
            .help(copyTitle)
            #else
            // A touch where the hidden button sits isn't meant for it.
            .allowsHitTesting(revealed)
            #endif
        }
    }
}

extension MarkdownFence where Accessory == EmptyView {
    public init(title: String, copyTitle: String = "Copy", copy: (() -> Void)?, wrap: Binding<Bool>? = nil,
                @ViewBuilder content: () -> Content) {
        self.init(title: title, copyTitle: copyTitle, copy: copy, wrap: wrap, accessory: { EmptyView() }, content: content)
    }
}

/// A fence's Wrap toggle, filled while long lines wrap.
private struct WrapButton: View {
    @Environment(\.conversationTheme) private var theme
    @Binding var wraps: Bool
    @State private var hovering = false

    var body: some View {
        Button { wraps.toggle() } label: {
            HStack(spacing: 6) {
                ConversationIconView(.arrowElbowDownLeft, size: 13)
                Text("Wrap").font(theme.font(size: 12, weight: .medium))
            }
            .foregroundStyle(wraps ? theme.text : theme.muted)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(theme.text.opacity(wraps ? 0.06 : hovering ? 0.03 : 0), in: Capsule())
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .accessibilityLabel("Wrap")
        .accessibilityValue(wraps ? "On" : "Off")
        .accessibilityAddTraits(wraps ? .isSelected : [])
    }
}
