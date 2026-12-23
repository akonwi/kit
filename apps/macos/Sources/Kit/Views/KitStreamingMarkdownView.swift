import KitPresentation
import KitStreamingMarkdown
import KitTranscript
import SwiftUI

struct KitStreamingMarkdownView: View {
    let stream: MarkdownStream
    @Environment(\.markdownImages) private var resolver
    let placeholderAnimated: Bool
    let richFadeMS: Double
    @Environment(\.mica) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pending = stream.document.preview.pending
        let source = String(stream.document.source.prefix(stream.document.visibleCount))
        let images = source.contains("![") ? MarkdownImageResolver.references(source, content: MarkdownContent(source: source, links: .kit)) : [:]
        VStack(alignment: .leading, spacing: MarkdownDocumentRow.blockSpacing) {
            StreamingMarkdownView(stream: stream, color: theme.text) { blocks in
                MarkdownBlocks(blocks: blocks, images: MarkdownImageResolver.references(source, content: MarkdownContent(source: source, links: .kit)))
            }
            switch pending {
            case .diagram, .figure:
                StreamingRichPlaceholder(label: pending == .diagram ? "MERMAID" : stream.document.figureLabel,
                                         animated: placeholderAnimated)
            default: EmptyView()
            }
        }
        .environment(\.markdownImages, resolver ?? .shared)
        .environment(\.streamingPulse, placeholderAnimated)
        .environment(\.streamingRichFade, reduceMotion ? 0 : richFadeMS / 1000)
        .font(.kit(size: 14)).textSelection(.enabled)
    }
}
