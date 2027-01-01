import SwiftUI

/// Current page, not completion status. Long sets leave room for the title.
struct MicaPageDots: View {
    @Environment(\.conversationTheme) private var theme
    let page: Int
    let count: Int

    #if os(macOS)
    static let diameter: CGFloat = 6
    #else
    static let diameter: CGFloat = 7
    #endif
    static let limit = 8
    static let spacing = diameter - 1

    var body: some View {
        Group {
            if count > Self.limit {
                Text("\(page + 1)/\(count)")
                    .font(theme.font(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
            } else {
                HStack(spacing: Self.spacing) {
                    ForEach(0..<count, id: \.self) { index in
                        Circle().fill(index == page ? theme.text : theme.surface.mix(with: theme.text, by: 0.245))
                            .frame(width: Self.diameter, height: Self.diameter)
                    }
                }
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Question \(page + 1) of \(count)")
    }
}
