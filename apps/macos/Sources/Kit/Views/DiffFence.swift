import SwiftUI

/// A Markdown diff fence (```diff or ```patch) in the fence card, drawn with
/// the rows tool output gives a unified diff. Long lines wrap at the card's
/// width, on their fills, until the reader turns Wrap off; then they scroll
/// sideways with the body, and the fills span its scrolled width.
struct DiffFence: View {
    @Environment(\.fenceWrapPosition) private var position
    let language: String
    let source: String
    private var choice = FenceWrapChoice()
    @State private var viewport: CGFloat = 0

    init(language: String, source: String) {
        self.language = language
        self.source = source
    }

    var body: some View {
        let diff = UnifiedDiff(fence: source)
        let wraps = choice.binding(FenceWrapCard(position: position, language: language, source: source), default: true)
        // A leading file name brings its own 6pt above it.
        let top: CGFloat = diff.lines.first.map { if case .header = $0 { 8 } else { 14 } } ?? 14
        FenceCard(label: language.uppercased(), copy: source, wrap: wraps) {
            if wraps.wrappedValue {
                UnifiedDiffView(diff: diff, fontSize: 12)
                    .padding(.top, top).padding(.bottom, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                KitScrollView(.horizontal) {
                    UnifiedDiffView(diff: diff, fontSize: 12, wraps: false)
                        .padding(.top, top).padding(.bottom, 14)
                        .frame(minWidth: viewport, alignment: .leading)
                }
                .scrollIndicators(.automatic)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewport = $0 }
            }
        }
    }
}
