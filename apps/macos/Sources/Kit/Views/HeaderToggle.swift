import SwiftUI

/// A pane header's small segmented control: segments side by side in a
/// hairline frame, the current one filled. A Markdown tab's Preview · Source
/// and the Diff pane's targets use it.
struct HeaderToggle<Content: View>: View {
    @Environment(\.mica) private var theme
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) { content }
            .padding(2)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border))
    }
}

/// One segment of a `HeaderToggle`: muted until hovered or selected. A
/// dimmed segment stays hoverable, so its tooltip can say why, but does
/// nothing when clicked.
struct HeaderToggleSegment<Label: View>: View {
    @Environment(\.mica) private var theme
    @Environment(\.isEnabled) private var enabled
    let selected: Bool
    var dimmed = false
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var hovering = false

    var body: some View {
        Button { if !dimmed { action() } } label: {
            label
                .font(.kit(size: 10, weight: .medium))
                .foregroundStyle(selected || (hovering && enabled && !dimmed) ? theme.text : theme.muted)
                .padding(.horizontal, 6).frame(height: 16)
                .background(selected ? theme.hover : .clear, in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(dimmed ? 0.45 : 1)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
