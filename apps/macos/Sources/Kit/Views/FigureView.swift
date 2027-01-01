import KitConversationUI
import KitFigures
import KitTranscript
import SwiftUI

/// A fenced figure (ADR 0054): a fence card titled by the figure's title,
/// or its kind, holding the figure drawn natively. A figure that isn't
/// drawn shows its source with the reason, as a Mermaid diagram does.
struct FigureBlockView: View {
    @Environment(\.mica) private var theme
    @Environment(\.compactCodeBlocks) private var compact
    let block: FigureBlock

    var body: some View {
        switch block.figure {
        case .success(let figure):
            if compact {
                FigureView(figure: figure).compactFence()
            } else {
                FenceCard(label: FigureView.title(of: figure), copy: block.fenced) {
                    FigureView(figure: figure).modifier(StreamingRichReveal()).figureInsets()
                }
            }
        case .failure(let notDrawn):
            VStack(alignment: .leading, spacing: 6) {
                CodeBlock(language: block.name, source: block.source, offersWrap: false)
                Text("Figure not drawn: \(notDrawn.reason)")
                    .font(.kit(size: 13)).italic().foregroundStyle(theme.muted)
            }
        }
    }
}
