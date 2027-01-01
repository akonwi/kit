import KitConversationUI
import KitFigures
import KitTranscript
import SwiftUI

/// A fenced figure (ADR 0054): the fence card titled by the figure's title,
/// or its kind, holding the figure drawn natively. A figure that isn't
/// drawn shows its source with the reason, as a Mermaid diagram does.
struct FigureBlockView: View {
    let block: FigureBlock

    var body: some View {
        switch block.figure {
        case .success(let figure):
            FenceCard(label: FigureView.title(of: figure), copy: block.fenced) {
                FigureView(figure: figure).figureInsets()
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
