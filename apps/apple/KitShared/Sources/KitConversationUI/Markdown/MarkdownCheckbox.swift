import SwiftUI

/// A task's box, in a list or a checklist figure. It shows what the author
/// wrote and isn't a control.
public struct MarkdownCheckbox: View {
    public enum State: Sendable {
        case open, done
        /// The task in hand, which only a checklist figure marks.
        case current
    }

    public static let size: CGFloat = 16
    @Environment(\.conversationTheme) private var theme
    private let state: State

    public init(_ state: State) {
        self.state = state
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4)
        ZStack {
            switch state {
            case .open: shape.strokeBorder(theme.muted, lineWidth: 1)
            case .current: shape.strokeBorder(theme.accent, lineWidth: 1)
            case .done:
                shape.fill(theme.muted)
                ConversationIconView(.check, size: 12).foregroundStyle(theme.surface)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityElement()
        .accessibilityLabel(label)
    }

    private var label: String {
        switch state {
        case .open: "Not done"
        case .done: "Done"
        case .current: "In progress"
        }
    }
}

extension View {
    /// Centers a task's box on the capitals of the first line beside it, in
    /// a row aligned on that line's baseline.
    public func markdownCheckboxAlignment(capHeight: CGFloat) -> some View {
        alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + capHeight / 2 }
    }
}
