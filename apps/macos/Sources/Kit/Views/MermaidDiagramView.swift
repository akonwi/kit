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
    @Environment(\.streamingPulse) private var streamingPulse
    let diagram: MermaidDiagram
    @State private var annotator = DiagramAnnotator()
    @State private var zoom = ImageZoom()
    @Environment(\.displayScale) private var displayScale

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

    private func card<Picture: View>(zoomable: Bool = false, @ViewBuilder _ picture: () -> Picture) -> some View {
        FenceCard(label: "MERMAID", copy: diagram.source,
                  open: openDiagram.map { open in { [source = diagram.source] in open(source) } },
                  accessory: AnyView(HStack(spacing: 0) {
                      if zoomable {
                          zoomButton("Zoom out", symbol: "minus") { zoom.step(by: 1 / 1.5) }
                          zoomButton("Zoom in", symbol: "plus") { zoom.step(by: 1.5) }
                          Button("Fit") { zoom.fit() }
                              .padding(.horizontal, 8)
                              .buttonStyle(HoverFillButtonStyle())
                              .font(.kit(size: 10)).foregroundStyle(theme.muted)
                              .help("Zoom to fit").accessibilityLabel("Zoom to fit")
                      }
                      if annotations != nil {
                          DiagramAnnotateButton(annotator: annotator, margin: FenceCard<EmptyView>.copyMargin)
                      }
                  })) {
            picture()
        }
    }

    private func zoomButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .medium)).frame(width: 24, height: 22)
        }
        .buttonStyle(HoverFillButtonStyle())
        .foregroundStyle(theme.muted)
        .help(title).accessibilityLabel(title)
    }

    @ViewBuilder private func graphicCard(_ graphic: MermaidGraphic, fonts: MermaidGraphic.Fonts) -> some View {
        if compact {
            KitScrollView(.horizontal) {
                MermaidGraphicPicture(graphic: graphic, fonts: fonts, colors: MermaidInks.colors(theme), dark: theme.dark)
                    .accessibilityValue(diagram.source)
            }.compactFence()
        } else {
            card(zoomable: true) {
                InlineDiagramCanvas(picture: DiagramPicture(diagram: diagram, content: .init(graphic: graphic, fonts: fonts),
                                                          theme: theme, displayScale: displayScale),
                                    zoom: zoom, annotator: annotator)
                    .modifier(StreamingRichReveal())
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
            card {
                if let streamingPulse { StreamingRichSkeleton(animated: streamingPulse) }
                else { progress }
            }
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

/// The same magnifying canvas as the diagram pane, bounded so a zoom
/// never changes the surrounding transcript's layout.
private struct InlineDiagramCanvas: View {
    let picture: DiagramPicture
    let zoom: ImageZoom
    let annotator: DiagramAnnotator
    @Environment(\.diagramAnnotations) private var annotations
    @Environment(\.sessionReadOnly) private var readOnly
    @State private var image: CGImage?
    @State private var width: CGFloat = 0

    private var height: CGFloat { min(picture.size.height + 28, 440) }

    private struct Render: Equatable {
        let picture: DiagramPicture
        let scale: CGFloat
    }

    var body: some View {
        let scale = zoom.fitted || image == nil
            ? min(1, (width - 28) / picture.size.width, (height - 28) / picture.size.height)
            : zoom.scale
        let render = Render(picture: picture, scale: picture.renderScale(zoom: scale, inline: true))
        ZStack {
            picture.theme.raised
            if let image {
                ImageCanvas(image: image, size: picture.size, zoom: zoom, checker: (picture.theme.raised, picture.theme.raised),
                            smoothsEnlarged: true, overlay: overlay,
                            overlayTakesPointer: { annotator.annotating && !readOnly }, inline: true)
            }
        }
        .frame(height: height)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task(id: render) {
            guard scale > 0 else { return }
            image = picture.image(scale: render.scale)
        }
        .accessibilityLabel("Mermaid diagram")
        .accessibilityValue(picture.diagram.source)
    }

    private var overlay: AnyView? {
        guard let annotations else { return nil }
        return AnyView(DiagramAnnotationLayer(source: picture.diagram.source, graphic: picture.content.graphic,
                                              annotator: annotator, draft: annotations.draft, tracksViewport: true)
            .environment(\.mica, picture.theme)
            .environment(\.sessionReadOnly, readOnly))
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
