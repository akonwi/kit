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
                FenceCard(label: (figure.title.isEmpty ? figure.kind.rawValue : figure.title).uppercased(), copy: block.fenced) {
                    FigureView(figure: figure).modifier(StreamingRichReveal()).padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case .failure(let notDrawn):
            VStack(alignment: .leading, spacing: 6) {
                CodeBlock(language: block.name, source: block.source, offersWrap: false)
                Text("Figure not drawn: \(notDrawn.reason)")
                    .font(.kit(size: 12)).italic().foregroundStyle(theme.muted)
            }
        }
    }
}
