import SwiftUI

/// A Markdown diff fence (```diff or ```patch) in the fence card, drawn with
/// the rows tool output gives a unified diff. Long lines wrap at the card's
/// width, on their fills.
struct DiffFence: View {
    let language: String
    let source: String

    var body: some View {
        let diff = UnifiedDiff(fence: source)
        FenceCard(label: language.uppercased(), copy: source) {
            UnifiedDiffView(diff: diff, fontSize: 12)
                // A leading file name brings its own 6pt above it.
                .padding(.top, diff.lines.first.map { if case .header = $0 { 8 } else { 14 } } ?? 14)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
