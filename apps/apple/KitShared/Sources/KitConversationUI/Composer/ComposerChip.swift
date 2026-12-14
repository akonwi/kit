import SwiftUI

/// A chip in the composer's row: the app's content, then × to remove it.
/// On the Mac it's a rounded rectangle on the surface with a hairline that
/// highlights on hover; on iOS a capsule.
public struct ComposerChip<Content: View>: View {
    @Environment(\.conversationTheme) private var theme
    let label: String
    let help: String
    let removeLabel: String
    let removeEnabled: Bool
    let removeIdentifier: String?
    let remove: () -> Void
    let content: Content
    #if os(macOS)
    @State private var hovering = false
    #endif

    /// - Parameters:
    ///   - label: What the chip is. On the Mac it's the chip's accessibility
    ///     label, and its × reads "Remove" and the label.
    ///   - help: On the Mac, the chip's tooltip.
    ///   - removeLabel: What the × says to accessibility, in place of
    ///     "Remove" and the label.
    ///   - removeEnabled: Whether the × can act.
    ///   - removeIdentifier: The ×'s accessibility identifier, for UI tests.
    ///   - remove: Removes what the chip stands for.
    public init(label: String, help: String = "", removeLabel: String? = nil, removeEnabled: Bool = true,
                removeIdentifier: String? = nil, remove: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.label = label
        self.help = help
        self.removeLabel = removeLabel ?? Self.removeLabel(for: label)
        self.removeEnabled = removeEnabled
        self.removeIdentifier = removeIdentifier
        self.remove = remove
        self.content = content()
    }

    /// What a chip's × says to accessibility by default.
    public static func removeLabel(for label: String) -> String { "Remove " + label }

    public var body: some View {
        #if os(macOS)
        HStack(spacing: 6) {
            content
            Button(action: remove) {
                ConversationIconView(.x, size: 10).frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(theme.muted)
            .disabled(!removeEnabled)
            .accessibilityLabel(removeLabel)
            .identified(removeIdentifier)
        }
        .font(theme.font(size: 12))
        .padding(.leading, 6).padding(.trailing, 4).padding(.vertical, 4)
        .background(hovering ? theme.hover : theme.surface, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.border, lineWidth: 1))
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        #else
        HStack(spacing: 0) {
            content
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(theme.font(size: 11, weight: .semibold))
                    .foregroundStyle(theme.muted)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!removeEnabled)
            .accessibilityLabel(removeLabel)
            .identified(removeIdentifier)
        }
        .padding(.trailing, 4)
        .background(theme.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(theme.border, lineWidth: 0.5) }
        #endif
    }
}

extension View {
    /// The accessibility identifier, when there is one.
    @ViewBuilder func identified(_ identifier: String?) -> some View {
        if let identifier { accessibilityIdentifier(identifier) } else { self }
    }
}
