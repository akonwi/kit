import KitConversationUI
import KitFigures
import KitTranscript
import SwiftUI

/// A fenced figure (ADR 0054): the fence card titled by the figure's title,
/// if it has one, holding the figure drawn natively. A figure that isn't
/// drawn shows its source with the reason, as a Mermaid diagram does.
struct FigureBlockView: View {
    let block: FigureBlock

    var body: some View {
        switch block.figure {
        case .success(let figure):
            FenceCard(label: figure.title, copy: block.fenced) {
                FigureView(figure: figure)
                    .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .failure(let notDrawn):
            VStack(alignment: .leading, spacing: 6) {
                CodeBlock(language: block.name, source: block.source, wrapping: .fixed)
                Text("Figure not drawn: \(notDrawn.reason)")
                    .font(.system(size: 13)).italic().foregroundStyle(Theme.muted)
            }
        }
    }
}
