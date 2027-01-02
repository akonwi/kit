import AppKit
import KitConversationUI
import KitMermaid
import KitMermaidScene
import KitTranscript
import SwiftUI
import UniformTypeIdentifiers

/// A transcript's Mermaid diagram on its own: fitted to its pane, zoomable,
/// and pannable, with its card's controls in the header and Copy Image and
/// Save As PNG in their More menu. It's drawn from
/// the same graphic as the transcript's card, again at each zoom it settles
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
    /// The session's server can't take comments now.
    @Environment(\.sessionReadOnly) private var readOnly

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
                    Text(error).font(.kit(size: 13)).foregroundStyle(theme.muted).padding(12)
                    Rule()
                }
                ZStack {
                    theme.card
                    if let image {
                        ImageCanvas(image: image, size: picture.size, zoom: zoom, checker: (theme.card, theme.card),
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
                    .font(.kit(size: 13)).italic().foregroundStyle(theme.muted)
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
            Text(picture.description).font(.kit(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.muted).lineLimit(1)
            Spacer(minLength: 0)
            DiagramToolbar(annotating: annotator.annotating,
                           zoomOut: { zoom.zoomOut() }, zoomIn: { zoom.zoomIn() }, fit: { zoom.fit() },
                           annotate: annotations != nil && (!readOnly || annotator.annotating) ? { annotator.toggle() } : nil,
                           open: nil) {
                Button("Actual Size") { zoom.actualSize() }
                Divider()
                Button("Copy Image") { copy(picture) }
                Button("Save As…") { save(picture) }
            }
        }
        .padding(.leading, 14).padding(.trailing, 2).frame(height: 44)
    }

    /// Annotate mode and waiting annotations' marks, over the diagram.
    private func annotationLayer(_ picture: DiagramPicture) -> AnyView? {
        guard let annotations else { return nil }
        return AnyView(DiagramAnnotationLayer(source: source, graphic: picture.content.graphic,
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

/// What a pane or an exported image draws: the diagram's graphic, laid out
/// for the app (ADR 0092), and the fonts it was laid out in.
struct DiagramContent: Equatable, Sendable {
    let graphic: MermaidGraphic
    let fonts: MermaidGraphic.Fonts

    /// What diagram draws, or why it isn't drawn.
    @MainActor static func of(_ diagram: MermaidDiagram) -> Result<DiagramContent, KitMermaid.NotDrawn> {
        let fonts = MermaidGraphic.Fonts.app()
        return diagram.graph.flatMap { MermaidGraphicCache.shared.graphic($0, source: diagram.source, fonts: fonts) }
            .map { DiagramContent(graphic: $0, fonts: fonts) }
    }
}

/// A drawn diagram in a theme, and the images made from it.
@MainActor
struct DiagramPicture: Equatable {
    let diagram: MermaidDiagram
    let content: DiagramContent
    let theme: MicaTheme
    /// The screen's scale, which the pane's image is drawn for.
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
        size = content.graphic.size
    }

    /// The header's description: the kind of diagram and its size.
    var description: String {
        let kind = switch diagram.graph {
        case .success(.flowchart): "Flowchart"
        case .success(.sequence): "Sequence diagram"
        case .success(.classDiagram): "Class diagram"
        case .success(.erDiagram): "ER diagram"
        case .success(.mindmap): "Mindmap"
        case .success(.pie): "Pie chart"
        case .success(.gantt): "Gantt chart"
        case .success(.timeline): "Timeline"
        case .success(.state): "State diagram"
        case .failure: "Diagram"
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
    func renderScale(zoom: CGFloat, inline: Bool = false) -> CGFloat {
        let wanted = inline ? max(0.1, (zoom * displayScale * 10).rounded(.up) / 10)
            : max(displayScale, (zoom * displayScale).rounded(.up))
        guard size.width > 0, size.height > 0 else { return wanted }
        let limit = min(Self.maximumSide / max(size.width, size.height),
                        (Self.maximumPixels / (size.width * size.height)).squareRoot())
        return inline ? min(wanted, limit) : max(1, min(wanted, limit.rounded(.down)))
    }

    /// The diagram drawn at `scale` pixels per point; on a plate of the
    /// card's color, with a margin, when it leaves the app.
    func image(scale: CGFloat, plate: Bool = false) -> CGImage? {
        let content = picture
            .padding(plate ? Self.plateMargin : 0)
            .background(plate ? theme.card : .clear)
            .environment(\.mica, theme)
            .environment(\.displayScale, displayScale)
            .environment(\.colorScheme, theme.dark ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = scale
        return renderer.cgImage
    }

    /// The diagram drawn at 100%.
    private var picture: some View {
        MermaidGraphicPicture(graphic: content.graphic, fonts: content.fonts, colors: MermaidInks.colors(theme),
                              dark: theme.dark)
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.diagram == rhs.diagram && lhs.content == rhs.content && lhs.theme == rhs.theme
            && lhs.displayScale == rhs.displayScale
    }
}
