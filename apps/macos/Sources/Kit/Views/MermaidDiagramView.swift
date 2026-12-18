import AppKit
import CoreText
import KitMermaid
import KitMermaidScene
import KitTranscript
import SwiftUI

/// A drawn Mermaid diagram, in the transcript's monospaced font and the
/// theme's colors for each role.
struct MermaidPicture: View {
    @Environment(\.mica) private var theme
    @Environment(\.displayScale) private var displayScale
    let diagram: MermaidDiagram
    let drawing: KitMermaid.Canvas
    var fontSize: CGFloat = 12

    var body: some View {
        // The layout's cells are as wide as the transcript's code font, so
        // text in the interface font fits wherever the terminal's does.
        let metrics = Self.metrics(for: Typography.shared.font(size: fontSize, mono: true), scale: displayScale)
        let scene = MermaidSceneCache.shared.scene(for: diagram.source, drawing: drawing, metrics: metrics)
        let colors = Self.colors(theme)
        let fonts = Fonts(size: fontSize)
        VStack(spacing: 0) {
            ForEach(scene.bands.indices, id: \.self) { index in
                let band = scene.bands[index]
                SwiftUI.Canvas { context, _ in
                    context.translateBy(x: 0, y: -band.top)
                    for index in band.elements {
                        draw(scene.elements[index], in: &context, colors: colors, fonts: fonts)
                    }
                }
                .frame(width: scene.size.width, height: band.height)
            }
        }
        .frame(width: scene.size.width, height: scene.size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Mermaid diagram")
        .accessibilityValue(diagram.source)
    }

    private struct Fonts {
        let node: Font, name: Font, small: Font, tag: Font, title: Font

        @MainActor init(size: CGFloat) {
            func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> Font {
                Font(Typography.shared.font(size: size, weight: weight))
            }
            node = font(size)
            name = font(size, .semibold)
            small = font(size - 1)
            tag = font(size - 3, .bold)
            title = font(size + 1, .semibold)
        }
    }

    private func draw(_ element: MermaidScene.Element, in context: inout GraphicsContext,
                      colors: [MermaidScene.Ink: Color], fonts: Fonts) {
        func ink(_ value: MermaidScene.Ink) -> Color { colors[value, default: theme.text] }
        switch element {
        case .stroke(let path, let value, let width, let dash, let phase):
            context.stroke(path, with: .color(ink(value)),
                           style: StrokeStyle(lineWidth: width, lineCap: .butt, lineJoin: .round, dash: dash,
                                              dashPhase: phase))
        case .fill(let path, let value):
            context.fill(path, with: .color(ink(value)))
        case .shape(let path, let fill, let stroke, let width, let dash, let lifted):
            if let fill {
                if lifted {
                    context.drawLayer { layer in
                        layer.addFilter(.shadow(color: .black.opacity(theme.dark ? 0.35 : 0.07), radius: 2, y: 1))
                        layer.fill(path, with: .color(ink(fill)))
                    }
                } else {
                    context.fill(path, with: .color(ink(fill)))
                }
            }
            context.stroke(path, with: .color(ink(stroke)),
                           style: StrokeStyle(lineWidth: width, lineJoin: .round, dash: dash))
        case .text(let text, let point, let style, let leading):
            let font: Font, color: Color
            switch style {
            case .node: (font, color) = (fonts.node, ink(.text))
            case .elsewhere: (font, color) = (fonts.node, ink(.secondary))
            case .name: (font, color) = (fonts.name, ink(.text))
            case .edgeLabel: (font, color) = (fonts.small, ink(.secondary))
            case .message: (font, color) = (fonts.node, ink(.text))
            case .note: (font, color) = (fonts.small, ink(.text))
            case .title: (font, color) = (fonts.title, ink(.text))
            }
            let resolved = context.resolve(Text(text).font(font).foregroundColor(color))
            if style == .message {
                // Clear the lifelines behind a message's text.
                let size = resolved.measure(in: CGSize(width: CGFloat.infinity, height: .infinity))
                context.fill(Path(CGRect(x: point.x - size.width / 2 - 3, y: point.y - size.height / 2,
                                         width: size.width + 6, height: size.height)), with: .color(ink(.card)))
            }
            if style == .edgeLabel {
                // Edge text sits on a pill over its line.
                let size = resolved.measure(in: CGSize(width: CGFloat.infinity, height: .infinity))
                let left = leading ? point.x - 6 : point.x - size.width / 2 - 6
                let pill = CGRect(x: left, y: point.y - size.height / 2 - 1.5,
                                  width: size.width + 12, height: size.height + 3)
                let shape = Path(roundedRect: pill, cornerRadius: pill.height / 2)
                context.fill(shape, with: .color(ink(.nodeFill)))
                context.stroke(shape, with: .color(ink(.blockStroke)), lineWidth: 1)
            }
            context.draw(resolved, at: point, anchor: leading ? .leading : .center)
        case .legend(let keyword, let condition, let point):
            // The keyword as a tag on the frame's line, then the condition,
            // both cleared from the line behind them.
            let tag = context.resolve(Text(keyword.uppercased()).font(fonts.tag).tracking(0.4)
                .foregroundColor(ink(.accent)))
            let tagSize = tag.measure(in: CGSize(width: CGFloat.infinity, height: .infinity))
            let pill = CGRect(x: point.x, y: point.y - tagSize.height / 2 - 2, width: tagSize.width + 10,
                              height: tagSize.height + 4)
            var end = pill.maxX
            var label: GraphicsContext.ResolvedText?
            if !condition.isEmpty {
                let text = context.resolve(Text(condition).font(fonts.small).foregroundColor(ink(.secondary)))
                end += 6 + text.measure(in: CGSize(width: CGFloat.infinity, height: .infinity)).width
                label = text
            }
            context.fill(Path(CGRect(x: pill.minX - 4, y: pill.minY, width: end - pill.minX + 8, height: pill.height)),
                         with: .color(ink(.card)))
            let tagShape = Path(roundedRect: pill, cornerRadius: 4, style: .continuous)
            context.fill(tagShape, with: .color(ink(.tagFill)))
            context.draw(tag, at: CGPoint(x: pill.midX, y: point.y), anchor: .center)
            if let label {
                context.draw(label, at: CGPoint(x: pill.maxX + 6, y: point.y), anchor: .leading)
            }
        }
    }

    /// Each ink's theme color, for this scene or a graphic.
    static func colors(_ theme: MicaTheme) -> [MermaidScene.Ink: Color] {
        Dictionary(uniqueKeysWithValues: MermaidScene.Ink.allCases.map { ($0, color($0, theme: theme)) })
    }

    /// The theme color of each ink. Lines are quieter than text, and fills
    /// stay close to the card so the diagram reads as part of it.
    static func color(_ ink: MermaidScene.Ink, theme: MicaTheme) -> Color {
        switch ink {
        case .line: theme.muted.mix(with: theme.border, by: 0.2)
        case .lifeline: theme.border.mix(with: theme.muted, by: 0.25)
        case .nodeFill: theme.dark ? theme.hover : theme.surface
        case .nodeStroke: theme.border.mix(with: theme.muted, by: 0.35)
        case .noteFill: theme.raised.mix(with: theme.accent, by: 0.08)
        case .noteStroke: theme.border.mix(with: theme.accent, by: 0.35)
        case .blockStroke: theme.border.mix(with: theme.muted, by: 0.15)
        case .tagFill: theme.raised.mix(with: theme.accent, by: 0.14)
        case .accent: theme.accent
        case .text: theme.text
        case .secondary: theme.muted
        case .card: theme.raised
        }
    }

    /// One cell is the font's advance wide and its line tall.
    static func metrics(for font: NSFont, scale: CGFloat) -> MermaidScene.Metrics {
        let advance = ("M" as NSString).size(withAttributes: [.font: font]).width
        let height = NSLayoutManager().defaultLineHeight(for: font)
        return MermaidScene.Metrics(cell: CGSize(width: advance, height: ceil(height)),
                                    line: max(1, (font.pointSize / 12).rounded()), scale: max(scale, 1))
    }
}

/// A fenced Mermaid diagram in Markdown: drawn when it can be, otherwise its
/// source with the reason it wasn't drawn.
struct MermaidBlock: View {
    @Environment(\.mica) private var theme
    @Environment(\.compactCodeBlocks) private var compact
    @Environment(\.openMermaidDiagram) private var openDiagram
    @Environment(\.diagramAnnotations) private var annotations
    @Environment(\.displayScale) private var displayScale
    let diagram: MermaidDiagram
    @State private var annotator = DiagramAnnotator()

    var body: some View {
        if let graph = diagram.graph {
            // State diagrams and flowcharts without subgraphs are drawn as
            // graphics, laid out off the main thread (ADR 0092).
            switch graph {
            case .success(let chart):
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
        } else {
            switch diagram.drawing {
            case .success(let drawing):
                if compact {
                    KitScrollView(.horizontal) { MermaidPicture(diagram: diagram, drawing: drawing) }
                        .compactFence()
                } else {
                    card {
                        MermaidPicture(diagram: diagram, drawing: drawing)
                            .overlay(alignment: .topLeading) { annotationLayer(drawing) }
                    }
                }
            case .failure(let notDrawn):
                notDrawnSource(notDrawn)
            }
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
        let picture = MermaidGraphicPicture(graphic: graphic, fonts: fonts, colors: MermaidPicture.colors(theme),
                                            dark: theme.dark)
            .accessibilityValue(diagram.source)
        if compact {
            KitScrollView(.horizontal) { picture }.compactFence()
        } else {
            card {
                picture.overlay(alignment: .topLeading) {
                    if let annotations {
                        DiagramAnnotationLayer(source: diagram.source, parts: .graphic(graphic), size: graphic.size,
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

    /// Annotate mode and waiting annotations' marks, over the picture.
    @ViewBuilder private func annotationLayer(_ drawing: KitMermaid.Canvas) -> some View {
        if let annotations {
            let metrics = MermaidPicture.metrics(for: Typography.shared.font(size: 12, mono: true), scale: displayScale)
            let scene = MermaidSceneCache.shared.scene(for: diagram.source, drawing: drawing, metrics: metrics)
            DiagramAnnotationLayer(source: diagram.source, parts: .cells(drawing, metrics), size: scene.size,
                                   annotator: annotator, draft: annotations.draft)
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
