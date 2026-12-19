import AppKit
import KitMermaid
import KitMermaidScene
import KitTranscript
import SwiftUI
import UniformTypeIdentifiers

/// A transcript's Mermaid diagram on its own: fitted to its pane, zoomable,
/// and pannable, with Copy and Save As PNG in the header. It's drawn from
/// the same scene as the transcript's card, again at each zoom it settles
/// on, so it stays sharp.
struct DiagramPane: View {
    @Environment(\.mica) private var theme
    @Environment(\.displayScale) private var displayScale
    let workspace: WorkspaceState
    let pane: WorkspacePane
    let source: String
    @State private var zoom = ImageZoom()
    @State private var image: CGImage?
    @State private var error: String?
    @State private var annotator = DiagramAnnotator()
    @Environment(\.diagramAnnotations) private var annotations

    /// Zoom shortcuts apply only to the diagram in the focused tile.
    private var focused: Bool { workspace.selected == pane && workspace.isVisible(pane) }

    var body: some View {
        let diagram = MermaidDiagram(source: source)
        VStack(spacing: 0) {
            switch DiagramContent.of(diagram) {
            case .success(let content):
                let picture = DiagramPicture(diagram: diagram, content: content, theme: theme, displayScale: displayScale)
                header(picture)
                Rule()
                if let error {
                    Text(error).font(.kit(size: 11)).foregroundStyle(theme.muted).padding(12)
                    Rule()
                }
                ZStack {
                    theme.raised
                    if let image {
                        ImageCanvas(image: image, size: picture.size, zoom: zoom, checker: (theme.raised, theme.raised),
                                    smoothsEnlarged: true, overlay: annotationLayer(picture),
                                    overlayTakesPointer: { [annotator] in annotator.annotating },
                                    wheelZooms: workspace.isVisible(pane))
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Mermaid diagram")
                .accessibilityValue(source)
                .task(id: Render(picture: picture, scale: picture.renderScale(zoom: zoom.scale))) {
                    image = picture.image(scale: picture.renderScale(zoom: zoom.scale))
                }
            case .failure(let notDrawn):
                Text("Diagram not drawn: \(notDrawn.reason)")
                    .font(.kit(size: 12)).italic().foregroundStyle(theme.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background { if focused { ZoomShortcuts(zoom: zoom) } }
    }

    private struct Render: Equatable {
        let picture: DiagramPicture
        let scale: CGFloat
    }

    private func header(_ picture: DiagramPicture) -> some View {
        HStack(spacing: 12) {
            Text(picture.description).font(.kit(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if annotations != nil { DiagramAnnotateButton(annotator: annotator) }
            ZoomControls(zoom: zoom)
            Button { copy(picture) } label: { IconView(.copy, size: 12) }
                .buttonStyle(.plain).foregroundStyle(theme.muted)
                .help("Copy image").accessibilityLabel("Copy image")
            Button("Save As…") { save(picture) }.buttonStyle(.plain).font(.kit(size: 11))
        }
        .foregroundStyle(theme.text)
        .padding(.horizontal, 20).frame(height: 38)
    }

    /// Annotate mode and waiting annotations' marks, over the diagram.
    private func annotationLayer(_ picture: DiagramPicture) -> AnyView? {
        guard let annotations else { return nil }
        return AnyView(DiagramAnnotationLayer(source: source, parts: picture.parts, size: picture.size,
                                              annotator: annotator, draft: annotations.draft)
            .environment(\.mica, theme))
    }

    private func copy(_ picture: DiagramPicture) {
        guard let image = picture.image(scale: picture.exportScale, plate: true) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([NSImage(cgImage: image, size: picture.plateSize)])
    }

    private func save(_ picture: DiagramPicture) {
        guard let image = picture.image(scale: picture.exportScale, plate: true),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            error = "Couldn’t draw the diagram as an image."; return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "diagram.png"
        panel.allowedContentTypes = [.png]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try data.write(to: url, options: .atomic) }
            catch { self.error = "Couldn’t save the image: " + error.localizedDescription }
        }
    }
}

/// What a pane or an exported image draws: Kit's cell layout traced as a
/// scene, or a graphic laid out for the app (ADR 0092).
enum DiagramContent: Equatable, Sendable {
    case cells(KitMermaid.Canvas)
    case graphic(MermaidGraphic, MermaidGraphic.Fonts)

    /// What diagram draws, or why it isn't drawn.
    @MainActor static func of(_ diagram: MermaidDiagram) -> Result<DiagramContent, KitMermaid.NotDrawn> {
        if let graph = diagram.graph {
            let fonts = MermaidGraphic.Fonts.app()
            return graph.flatMap { MermaidGraphicCache.shared.graphic($0, source: diagram.source, fonts: fonts) }
                .map { .graphic($0, fonts) }
        }
        return diagram.drawing.map { .cells($0) }
    }
}

/// A drawn diagram in a theme, and the images made from it.
@MainActor
struct DiagramPicture: Equatable {
    let diagram: MermaidDiagram
    let content: DiagramContent
    let theme: MicaTheme
    /// The screen's scale, which the scene's lines are snapped to.
    let displayScale: CGFloat
    /// The diagram's size at 100%, in points.
    let size: CGSize

    /// The margin around an exported diagram, in points.
    static let plateMargin: CGFloat = 16
    /// The largest image drawn for the pane, by side and by pixel count.
    static let maximumSide: CGFloat = 8192
    static let maximumPixels: CGFloat = 16_000_000

    init(diagram: MermaidDiagram, content: DiagramContent, theme: MicaTheme, displayScale: CGFloat) {
        self.diagram = diagram; self.content = content; self.theme = theme; self.displayScale = displayScale
        switch content {
        case .cells(let drawing):
            size = MermaidSceneCache.shared.scene(for: diagram.source, drawing: drawing, metrics: Self.metrics(displayScale)).size
        case .graphic(let graphic, _):
            size = graphic.size
        }
    }

    init(diagram: MermaidDiagram, drawing: KitMermaid.Canvas, theme: MicaTheme, displayScale: CGFloat) {
        self.init(diagram: diagram, content: .cells(drawing), theme: theme, displayScale: displayScale)
    }

    private static func metrics(_ displayScale: CGFloat) -> MermaidScene.Metrics {
        MermaidPicture.metrics(for: Typography.shared.font(size: 12, mono: true), scale: displayScale)
    }

    /// Where its parts are drawn, for Annotate mode.
    var parts: MermaidPartMap {
        switch content {
        case .cells(let drawing): .cells(drawing, Self.metrics(displayScale))
        case .graphic(let graphic, _): .graphic(graphic)
        }
    }

    /// The header's description: the kind of diagram and its size.
    var description: String {
        let kind = switch content {
        case .cells(let drawing): drawing.kind == .flowchart ? "flowchart" : "sequence diagram"
        case .graphic:
            switch diagram.graph {
            case .success(.flowchart): "flowchart"
            case .success(.sequence): "sequence diagram"
            default: "state diagram"
            }
        }
        return "\(kind) · \(Int(size.width.rounded())) × \(Int(size.height.rounded()))"
    }

    /// An exported image's size in points, margin included.
    var plateSize: CGSize {
        CGSize(width: size.width + Self.plateMargin * 2, height: size.height + Self.plateMargin * 2)
    }

    /// Copies and saved images are drawn at twice their size, or the
    /// screen's scale where that's more, and no more than the image limits
    /// allow.
    var exportScale: CGFloat {
        let wanted = max(2, displayScale)
        let size = plateSize
        guard size.width > 0, size.height > 0 else { return wanted }
        let limit = min(Self.maximumSide / max(size.width, size.height),
                        (Self.maximumPixels / (size.width * size.height)).squareRoot())
        return max(1, min(wanted, limit))
    }

    /// The pixels per point to draw the pane's image at for a zoom: enough
    /// for the screen at that zoom, in whole steps so small zoom changes
    /// reuse the image, and never more than the image limits allow.
    func renderScale(zoom: CGFloat) -> CGFloat {
        let wanted = max(displayScale, (zoom * displayScale).rounded(.up))
        guard size.width > 0, size.height > 0 else { return wanted }
        let limit = min(Self.maximumSide / max(size.width, size.height),
                        (Self.maximumPixels / (size.width * size.height)).squareRoot())
        return max(1, min(wanted, limit.rounded(.down)))
    }

    /// The diagram drawn at `scale` pixels per point; on a plate of the
    /// card's color, with a margin, when it leaves the app.
    func image(scale: CGFloat, plate: Bool = false) -> CGImage? {
        let content = picture
            .padding(plate ? Self.plateMargin : 0)
            .background(plate ? theme.raised : .clear)
            .environment(\.mica, theme)
            .environment(\.displayScale, displayScale)
            .environment(\.colorScheme, theme.dark ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = scale
        return renderer.cgImage
    }

    /// The diagram drawn at 100%.
    @ViewBuilder private var picture: some View {
        switch content {
        case .cells(let drawing):
            MermaidPicture(diagram: diagram, drawing: drawing)
        case .graphic(let graphic, let fonts):
            MermaidGraphicPicture(graphic: graphic, fonts: fonts, colors: MermaidPicture.colors(theme), dark: theme.dark)
        }
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.diagram == rhs.diagram && lhs.content == rhs.content && lhs.theme == rhs.theme
            && lhs.displayScale == rhs.displayScale
    }
}
