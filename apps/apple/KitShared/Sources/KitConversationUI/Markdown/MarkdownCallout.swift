import SwiftUI

/// A GitHub alert in an answer: its kind's icon and heading over its blocks,
/// on a light tint of the kind's color. Note and important share the accent.
public struct MarkdownCallout<Content: View>: View {
    @Environment(\.conversationTheme) private var theme
    private let kind: MarkdownCalloutKind
    private let title: String
    private let content: Content

    /// - Parameter title: What the author named it, after the kind; or empty.
    public init(_ kind: MarkdownCalloutKind, title: String = "", @ViewBuilder content: () -> Content) {
        self.kind = kind
        self.title = title
        self.content = content()
    }

    public var body: some View {
        let color = kind.color(theme)
        let shape = RoundedRectangle(cornerRadius: 8)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ConversationIconView(kind.icon, size: 15)
                Text(kind.heading(title: title))
                    .font(theme.font(size: 14, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(color)
            content
        }
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 14, trailing: 16))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.07), in: shape)
        .overlay(shape.strokeBorder(color.opacity(0.25), lineWidth: 1))
    }
}

/// The five GitHub alerts, named as their markers are.
public enum MarkdownCalloutKind: String, CaseIterable, Sendable {
    case note, tip, important, warning, caution

    /// The kind, then the author's title when there is one.
    func heading(title: String) -> String {
        let label = rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        return title.isEmpty ? label : "\(label) · \(title)"
    }

    var icon: ConversationIcon {
        switch self {
        case .note: .info
        case .tip: .lightbulb
        case .important: .warningCircle
        case .warning: .warning
        case .caution: .warningOctagon
        }
    }

    func color(_ theme: ConversationTheme) -> Color {
        switch self {
        case .note, .important: theme.accent
        case .tip: theme.success
        case .warning: theme.warning
        case .caution: theme.danger
        }
    }
}
