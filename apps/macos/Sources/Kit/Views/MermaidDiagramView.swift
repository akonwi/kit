import AppKit
import CoreText
import KitMermaid
import KitMermaidScene
import KitTranscript
import SwiftUI

/// The theme's color for each ink a diagram's graphic names.
enum MermaidInks {
    /// Each ink's theme color.
    static func colors(_ theme: MicaTheme) -> [MermaidGraphic.Ink: Color] {
        Dictionary(uniqueKeysWithValues: MermaidGraphic.Ink.allCases.map { ($0, color($0, theme: theme)) })
    }

    /// The theme color of each ink. Lines are quieter than text, and fills
    /// stay close to the card so the diagram reads as part of it.
    static func color(_ ink: MermaidGraphic.Ink, theme: MicaTheme) -> Color {
        switch ink {
        case .line: theme.muted.mix(with: theme.border, by: 0.2)
        case .lifeline: theme.border.mix(with: theme.muted, by: 0.25)
        case .nodeFill: theme.dark ? theme.hover : theme.surface
        case .nodeStroke: theme.border.mix(with: theme.muted, by: 0.35)
        case .noteFill: theme.raised.mix(with: theme.accent, by: 0.08)
        case .noteStroke: theme.border.mix(with: theme.accent, by: 0.35)
        case .blockStroke: theme.border.mix(with: theme.muted, by: 0.15)
        case .tagFill: theme.raised.mix(with: theme.accent, by: 0.14)
        case .text: theme.text
        case .secondary: theme.muted
        case .card: theme.raised
        }
    }
}

/// A fenced Mermaid diagram in Markdown: drawn when it can be, otherwise its
/// source with the reason it wasn't drawn.
struct MermaidBlock: View {
    @Environment(\.mica) private var theme
    @Environment(\.compactCodeBlocks) private var compact
    @Environment(\.openMermaidDiagram) private var openDiagram
    @Environment(\.diagramAnnotations) private var annotations
    let diagram: MermaidDiagram
    @State private var annotator = DiagramAnnotator()

    var body: some View {
        switch diagram.graph {
        case .success(let chart):
            // Diagrams are drawn as graphics, laid out off the main thread
            // (ADR 0092).
            let fonts = MermaidGraphic.Fonts.app()
            let source = diagram.source
            MermaidGraphicLoader(diagram: "\(fonts.key)\n\(source)", request: "\(fonts.key)\n\(source)") {
                MermaidGraphicCache.shared.cached(source: source, fonts: fonts, fitting: nil)
            } load: {
                MermaidGraphicCache.shared.layOut(chart, source: source, fonts: fonts, fitting: nil)
            } drawn: { graphic in
                graphicCard(graphic, fonts: fonts)
            } failed: { notDrawn in
                notDrawnSource(notDrawn)
            } pending: {
                pendingCard
            }
        case .failure(let notDrawn): notDrawnSource(notDrawn)
        }
    }

    /// The fence card a drawn diagram sits in, scrolling sideways when it's
    /// wider than the card.
    private func card<Picture: View>(@ViewBuilder _ picture: () -> Picture) -> some View {
        FenceCard(label: "MERMAID", copy: diagram.source,
                  open: openDiagram.map { open in { [source = diagram.source] in open(source) } },
                  accessory: annotations.map { _ in
                      AnyView(DiagramAnnotateButton(annotator: annotator, margin: FenceCard<EmptyView>.copyMargin))
                  }) {
            KitScrollView(.horizontal) {
                picture().padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private func graphicCard(_ graphic: MermaidGraphic, fonts: MermaidGraphic.Fonts) -> some View {
        let picture = MermaidGraphicPicture(graphic: graphic, fonts: fonts, colors: MermaidInks.colors(theme),
                                            dark: theme.dark)
            .accessibilityValue(diagram.source)
        if compact {
            KitScrollView(.horizontal) { picture }.compactFence()
        } else {
            card {
                picture.overlay(alignment: .topLeading) {
                    if let annotations {
                        DiagramAnnotationLayer(source: diagram.source, graphic: graphic,
                                               annotator: annotator, draft: annotations.draft)
                    }
                }
            }
        }
    }

    /// The card a diagram is drawn in while it's laid out.
    @ViewBuilder private var pendingCard: some View {
        let progress = ProgressView().controlSize(.small)
            .frame(maxWidth: .infinity, minHeight: Self.pendingHeight)
            .accessibilityLabel("Laying out the diagram")
        if compact {
            progress.compactFence()
        } else {
            card { progress }
        }
    }

    /// The height of a card whose diagram is being laid out.
    static let pendingHeight: CGFloat = 60

    /// The source, with why it isn't drawn.
    private func notDrawnSource(_ notDrawn: KitMermaid.NotDrawn) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            CodeBlock(language: "mermaid", source: diagram.source, offersWrap: false)
            Text("Diagram not drawn: \(notDrawn.reason)")
                .font(.kit(size: 12)).italic().foregroundStyle(theme.muted)
        }
    }
}

extension MermaidGraphic.Fonts {
    /// The app's interface font, as a diagram's text is set in a transcript:
    /// node text at size, edge text a point smaller, the title semibold and
    /// a point larger.
    @MainActor static func app(size: CGFloat = 12) -> MermaidGraphic.Fonts {
        MermaidGraphic.Fonts(node: Typography.shared.font(size: size) as CTFont,
                             label: Typography.shared.font(size: size - 1) as CTFont,
                             title: Typography.shared.font(size: size + 1, weight: .semibold) as CTFont)
    }
}
