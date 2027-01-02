import KitConversationUI
import KitMermaid
import KitMermaidScene
import KitTranscript
import SwiftUI
import UIKit

/// A fenced Mermaid diagram, drawn as a graphic in the fence card with ⤢ to
/// open it alone. It's laid out to fit the column where it can, turning a
/// sideways diagram downward where it can (ADR 0092). The inline viewport
/// fits the result and supports pinch and two-finger pan. A diagram that can't be drawn shows
/// its source with the reason.
struct MermaidBlock: View {
    let diagram: MermaidDiagram
    @State private var opened: Opening?
    @State private var zoom: MermaidZoomRequest?
    @Environment(\.displayScale) private var displayScale
    /// The card's width, once laid out, which a graphic fits.
    @State private var width: CGFloat?
    @Environment(\.diagramAnnotations) private var annotations
    @Environment(\.colorScheme) private var scheme

    /// How the diagram is opened alone: to read, or to pick a part of.
    private enum Opening: String, Identifiable {
        case reading, annotating
        var id: String { rawValue }
    }

    /// The space either side of a diagram in its card.
    static let inset: CGFloat = 14
    private static let maximumViewportHeight: CGFloat = 440

    var body: some View {
        Group {
            switch diagram.graph {
            case .success(let chart): graphicCard(chart)
            case .failure(let notDrawn): notDrawnSource(notDrawn)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
            if $0 > Self.inset * 2 { width = $0 }
        }
    }

    /// The diagram's graphic, laid out off the main thread to fit
    /// the card (ADR 0092). It's laid out once the card's width is known, so
    /// it's laid out to fit it from the start.
    @ViewBuilder private func graphicCard(_ chart: GraphDiagram) -> some View {
        if let width {
            let cache = MermaidGraphicCache.shared
            let source = diagram.source
            let fitting = width - Self.inset * 2
            let diagramID = "\(MermaidGraphic.Fonts.app.key)\n\(source)"
            MermaidGraphicLoader(diagram: diagramID, request: "\(fitting) \(diagramID)") {
                cache.cached(source: source, fonts: .app, fitting: fitting)
            } load: {
                let fitted = cache.layOut(chart, source: source, fonts: .app, fitting: fitting)
                // The layout its source asks for, to open it alone, is laid
                // out in fitting it.
                _ = cache.graphic(chart, source: source, fonts: .app, fitting: nil)
                return fitted
            } drawn: { graphic in
                // Opened alone, it keeps the layout its source asks for.
                let natural = (try? cache.cached(source: source, fonts: .app, fitting: nil)?.result.get()) ?? graphic
                card(graphic, natural: natural)
            } failed: { notDrawn in
                notDrawnSource(notDrawn)
            } pending: {
                pendingCard
            }
        } else {
            pendingCard
        }
    }

    /// The card a diagram is drawn in while it's laid out. It is as wide as
    /// any card, so the width a diagram fits is known when it's laid out.
    private var pendingCard: some View {
        FenceCard(label: "Mermaid", copy: diagram.source) {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: Self.pendingHeight)
                .accessibilityLabel("Laying out the diagram")
        }
    }

    /// The height of a card whose diagram is being laid out.
    static let pendingHeight: CGFloat = 60

    /// The fence card a laid-out diagram sits in; opened alone, it shows
    /// natural, the layout its source asks for.
    private func card(_ graphic: MermaidGraphic, natural: MermaidGraphic) -> some View {
        let image = MermaidImage(diagram: diagram, graphic: graphic, scheme: scheme, displayScale: displayScale,
                                 inset: Self.inset)
        return FenceCard(label: "Mermaid", copy: diagram.source) {
            DiagramToolbar(zoomOut: { zoom = MermaidZoomRequest(action: .out) }, zoomIn: { zoom = MermaidZoomRequest(action: .in) },
                           fit: { zoom = MermaidZoomRequest(action: .fit) },
                           annotate: annotations == nil ? nil : { opened = .annotating }, open: { opened = .reading })
        } content: {
            MermaidZoomingView(image: image, inline: true, zoom: zoom)
                .frame(width: width, height: min(image.size.height, Self.maximumViewportHeight))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Mermaid diagram")
                .accessibilityValue(diagram.source)
                .accessibilityIdentifier("mermaid-diagram")
        }
        .fullScreenCover(item: $opened) { opening in
            MermaidScreen(diagram: diagram, graphic: natural, annotations: annotations,
                          annotator: Self.annotator(annotating: opening == .annotating))
        }
    }

    private static func annotator(annotating: Bool) -> DiagramAnnotator {
        let annotator = DiagramAnnotator()
        if annotating { annotator.start() }
        return annotator
    }

    private func notDrawnSource(_ notDrawn: KitMermaid.NotDrawn) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            CodeBlock(language: "mermaid", source: diagram.source, wrapping: .fixed)
            Text("Diagram not drawn: \(notDrawn.reason)")
                .font(.system(size: 13)).italic().foregroundStyle(Theme.muted)
        }
    }
}

extension MermaidGraphic.Fonts {
    /// The system font at the size a diagram's text is set in.
    static let app = MermaidGraphic.Fonts.system(size: 13)
}

extension EnvironmentValues {
    /// The session's diagram comments, where a diagram can be annotated.
    @Entry var diagramAnnotations: DiagramAnnotationDraft? = nil
}

/// A diagram alone, to drag around and pinch. It opens fitted to the
/// screen's width, or at full size when that's smaller. With the session's
/// diagram comments, Annotate turns taps into picking a part to comment on;
/// parts with a waiting comment carry a mark.
struct MermaidScreen: View {
    let diagram: MermaidDiagram
    let graphic: MermaidGraphic
    var annotations: DiagramAnnotationDraft? = nil
    @State var annotator: DiagramAnnotator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var scheme

    init(diagram: MermaidDiagram, graphic: MermaidGraphic, annotations: DiagramAnnotationDraft? = nil,
         annotator: DiagramAnnotator = DiagramAnnotator()) {
        self.diagram = diagram
        self.graphic = graphic
        self.annotations = annotations
        _annotator = State(initialValue: annotator)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MermaidZoomingView(image: MermaidImage(diagram: diagram, graphic: graphic, scheme: scheme,
                                                       displayScale: displayScale),
                                   marks: MermaidMarks(annotating: annotator.annotating, hovered: annotator.hovered,
                                                       picked: annotator.selected,
                                                       marked: annotations?.parts(of: diagram.source) ?? []),
                                   pick: { annotator.click($0) }, hover: { annotator.hover($0) })
                    .background(Theme.card)
                    .ignoresSafeArea(edges: annotator.selected == nil ? .bottom : [])
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Mermaid diagram")
                    .accessibilityValue(diagram.source)
                    .accessibilityIdentifier("mermaid-diagram")
                if let annotations, let picked = annotator.selected {
                    DiagramCommentEditor(annotator: annotator,
                                         words: (try? DiagramAnnotationText.words(diagram.source, picked)) ?? "this part",
                                         error: annotations.error) {
                        annotator.commit(to: annotations, source: diagram.source)
                    }
                    .id(picked)
                }
            }
            // Under the keyboard too, whose corners show what's behind it.
            .background { Theme.card.ignoresSafeArea() }
            .navigationTitle("Diagram")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if annotations != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Toggle("Annotate", isOn: Binding(get: { annotator.annotating }, set: { $0 ? annotator.start() : annotator.stop() }))
                            .toggleStyle(AnnotateToggleStyle())
                            .accessibilityIdentifier("mermaid-annotate")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("mermaid-done")
                }
            }
        }
        .accessibilityIdentifier("mermaid-screen")
    }
}

/// Annotate as the title bar shows it: the icon diagrams' cards use, in the
/// accent on a round fill while it's on.
private struct AnnotateToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            ConversationIcon.chatCircle.image.resizable().frame(width: 20, height: 20)
                .foregroundStyle(configuration.isOn ? Theme.accent : Theme.text)
                .frame(width: 36, height: 36)
                .background(Theme.text.opacity(configuration.isOn ? 0.08 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

/// What Annotate mode shows over a diagram: the part a pointer is over,
/// the part picked, and the parts with a waiting comment.
struct MermaidMarks: Equatable {
    var annotating = false
    var hovered: Part?
    var picked: Part?
    var marked: [Part] = []
}

/// A diagram drawn as an image at a given resolution: its graphic with a
/// margin around it, in the theme's colors.
@MainActor
struct MermaidImage: Equatable {
    let diagram: MermaidDiagram
    let graphic: MermaidGraphic
    let scheme: ColorScheme
    let displayScale: CGFloat

    /// The space around the diagram, in points.
    static let margin: CGFloat = 20
    var inset: CGFloat = Self.margin
    /// The largest image drawn, by side and by pixel count.
    static let maximumSide: CGFloat = 8192
    static let maximumPixels: CGFloat = 16_000_000

    /// The image's size in points: the diagram's and its inset.
    var size: CGSize {
        CGSize(width: graphic.size.width + inset * 2, height: graphic.size.height + inset * 2)
    }

    /// The part drawn under a point in the image, if any.
    func part(at point: CGPoint) -> Part? {
        graphic.part(at: CGPoint(x: point.x - inset, y: point.y - inset))
    }

    /// Where a part is drawn, in the diagram's points.
    func highlight(_ part: Part) -> MermaidHighlight {
        graphic.highlight(part)
    }

    /// The pixels per point for a zoom: enough for the screen at that
    /// zoom, in whole steps, and no more than the image limits allow.
    func scale(zoom: CGFloat, inline: Bool = false) -> CGFloat {
        let wanted = inline ? max(0.1, (zoom * displayScale * 10).rounded(.up) / 10)
            : max(displayScale, (zoom * displayScale).rounded(.up))
        let size = size
        guard size.width > 0, size.height > 0 else { return wanted }
        let limit = min(Self.maximumSide / max(size.width, size.height),
                        (Self.maximumPixels / (size.width * size.height)).squareRoot())
        return inline ? min(wanted, limit) : max(1, min(wanted, limit.rounded(.down)))
    }

    func render(scale: CGFloat) -> UIImage? {
        let renderer = ImageRenderer(content: picture
            .padding(inset)
            .environment(\.colorScheme, scheme)
            .environment(\.displayScale, displayScale))
        renderer.scale = scale
        renderer.isOpaque = false
        return renderer.uiImage
    }

    private var picture: some View {
        MermaidGraphicPicture(graphic: graphic, fonts: .app, colors: MermaidInks.colors(scheme), dark: scheme == .dark)
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.diagram == rhs.diagram && lhs.graphic == rhs.graphic && lhs.scheme == rhs.scheme
            && lhs.displayScale == rhs.displayScale && lhs.inset == rhs.inset
    }
}

struct MermaidZoomRequest: Equatable {
    enum Action { case `in`, out, fit }
    let action: Action
    private let id = UUID()
}

/// A diagram's image in a scroll view that pans and pinches, from the
/// width that fits up to three times its size. The image is drawn again
/// at each zoom it settles on, so it stays sharp. It isn't a hosted
/// SwiftUI view under the zoom's transform: that one lays itself out at
/// its scaled frame and draws only part of a diagram wider than the screen.
/// In Annotate mode a tap picks the part under it, and a pointer outlines
/// the part it's over; the outlines ride the zoom.
struct MermaidZoomingView: UIViewRepresentable {
    let image: MermaidImage
    var inline = false
    var zoom: MermaidZoomRequest?
    var marks = MermaidMarks()
    var pick: (Part?) -> Void = { _ in }
    var hover: (Part?) -> Void = { _ in }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MermaidScrollView, context: Context) -> CGSize? {
        guard inline, let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MermaidScrollView {
        let scroll = MermaidScrollView()
        scroll.inline = inline
        scroll.delegate = context.coordinator
        if inline {
            // The outer transcript owns one-finger swipes, including over
            // a zoomed diagram. The card owns two-finger gestures only.
            scroll.panGestureRecognizer.minimumNumberOfTouches = 2
            scroll.panGestureRecognizer.maximumNumberOfTouches = 2
            scroll.bounces = false
            scroll.onRefit = { [weak coordinator = context.coordinator] in coordinator?.redraw() }
        }
        scroll.maximumZoomScale = 3
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.bouncesZoom = true
        scroll.contentInsetAdjustmentBehavior = .never
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.isEnabled = false
        scroll.addGestureRecognizer(tap)
        context.coordinator.tap = tap
        let pointer = UIHoverGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hovered(_:)))
        pointer.isEnabled = false
        scroll.addGestureRecognizer(pointer)
        context.coordinator.pointer = pointer
        return scroll
    }

    func updateUIView(_ scroll: MermaidScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.scroll = scroll
        coordinator.pick = pick
        coordinator.hover = hover
        coordinator.tap?.isEnabled = marks.annotating
        coordinator.pointer?.isEnabled = marks.annotating
        if coordinator.image != image {
            let geometryChanged = coordinator.image?.size != image.size
            coordinator.image = image
            coordinator.invalidateDrawing()
            if geometryChanged { scroll.show(size: image.size) }
            coordinator.redraw()
        }
        if coordinator.request != zoom {
            coordinator.request = zoom
            if let zoom {
                scroll.apply(zoom.action)
                coordinator.redraw()
            }
        }
        scroll.overlay.show(marks, in: image)
    }

    @MainActor final class Coordinator: NSObject, UIScrollViewDelegate {
        var image: MermaidImage?
        weak var scroll: MermaidScrollView?
        weak var tap: UITapGestureRecognizer?
        weak var pointer: UIHoverGestureRecognizer?
        var pick: (Part?) -> Void = { _ in }
        var hover: (Part?) -> Void = { _ in }
        /// The scale the shown image was drawn at.
        private(set) var drawnScale: CGFloat = 0
        var request: MermaidZoomRequest?

        func invalidateDrawing() { drawnScale = 0 }

        /// The part under a point in the image's own points.
        func part(at point: CGPoint) -> Part? { image?.part(at: point) }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = scroll?.imageView, gesture.state == .ended else { return }
            tapped(at: gesture.location(in: view))
        }

        /// Picks the part under a tap at a point in the image's own points.
        func tapped(at point: CGPoint) { pick(part(at: point)) }

        @objc func hovered(_ gesture: UIHoverGestureRecognizer) {
            guard let view = scroll?.imageView else { return }
            switch gesture.state {
            case .began, .changed: hover(part(at: gesture.location(in: view)))
            default: hover(nil)
            }
        }

        func viewForZooming(in scroll: UIScrollView) -> UIView? { (scroll as? MermaidScrollView)?.imageView }

        func scrollViewDidZoom(_ scroll: UIScrollView) {
            (scroll as? MermaidScrollView)?.center()
        }

        func scrollViewDidEndZooming(_ scroll: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            redraw()
        }

        /// Draws the image for the current zoom, when that needs more pixels
        /// than the one shown, or it's the first.
        func redraw() {
            guard let image, let scroll else { return }
            if scroll.inline && !scroll.hasViewport { return }
            let scale = image.scale(zoom: scroll.zoomScale, inline: scroll.inline)
            guard scale != drawnScale, let drawn = image.render(scale: scale) else { return }
            drawnScale = scale
            scroll.imageView.image = drawn
        }
    }
}

/// A scroll view that shows an image at its size in points, fits its width
/// once laid out, and keeps an image smaller than itself in the middle.
final class MermaidScrollView: UIScrollView {
    let imageView = UIImageView()
    /// Annotate mode's outlines and marks, over the image in its points.
    let overlay = MermaidAnnotationOverlay()
    var inline = false
    private var fittedBounds: CGSize?
    var hasViewport: Bool { fittedBounds != nil }
    var onRefit: (() -> Void)?

    func show(size: CGSize) {
        if imageView.superview == nil {
            imageView.contentMode = .scaleToFill
            addSubview(imageView)
            imageView.addSubview(overlay)
        }
        zoomScale = 1
        imageView.frame = CGRect(origin: .zero, size: size)
        overlay.frame = CGRect(origin: .zero, size: size)
        contentSize = size
        fittedBounds = nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let natural = imageView.bounds.size
        guard bounds.width > 0, bounds.height > 0, natural.width > 0 else { return }
        let firstLayout = fittedBounds == nil
        let refits = firstLayout || (inline && fittedBounds != bounds.size)
        if refits {
            let wasFit = abs(zoomScale - minimumZoomScale) < 0.001
            fittedBounds = bounds.size
            let width = min(1, bounds.width / natural.width)
            minimumZoomScale = min(width, bounds.height / natural.height)
            if firstLayout || wasFit { zoomScale = inline ? minimumZoomScale : width }
        }
        center()
        if refits { onRefit?() }
    }

    func apply(_ action: MermaidZoomRequest.Action) {
        layoutIfNeeded()
        if action == .fit {
            zoomScale = minimumZoomScale
            center()
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
            return
        }
        let factor: CGFloat = 1.5
        let target = max(minimumZoomScale, min(maximumZoomScale, zoomScale * (action == .in ? factor : 1 / factor)))
        guard abs(zoomScale - target) > 0.001 else { return }
        let anchor = imageView.convert(CGPoint(x: bounds.midX, y: bounds.midY), from: self)
        let size = CGSize(width: bounds.width / target, height: bounds.height / target)
        zoom(to: CGRect(x: anchor.x - size.width / 2, y: anchor.y - size.height / 2,
                        width: size.width, height: size.height), animated: false)
    }

    func center() {
        let x = max(0, (bounds.width - imageView.frame.width) / 2)
        let y = max(0, (bounds.height - imageView.frame.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }
}

/// The theme's color for each ink a diagram's graphic names.
enum MermaidInks {
    /// The theme color of each ink, as on the Mac: lines are quieter than
    /// text, and fills stay close to the card so the diagram reads as part
    /// of it.
    static func colors(_ scheme: ColorScheme) -> [MermaidGraphic.Ink: Color] {
        Dictionary(uniqueKeysWithValues: MermaidGraphic.Ink.allCases.map { ($0, color($0, scheme: scheme)) })
    }

    static func color(_ ink: MermaidGraphic.Ink, scheme: ColorScheme) -> Color {
        switch ink {
        case .line: Theme.muted.mix(with: Theme.border, by: 0.2)
        case .lifeline: Theme.border.mix(with: Theme.muted, by: 0.25)
        case .nodeFill: scheme == .dark ? Theme.hover : Theme.surface
        case .nodeStroke: Theme.border.mix(with: Theme.muted, by: 0.35)
        case .noteFill: Theme.raised.mix(with: Theme.accent, by: 0.08)
        case .noteStroke: Theme.border.mix(with: Theme.accent, by: 0.35)
        case .blockStroke: Theme.border.mix(with: Theme.muted, by: 0.15)
        case .tagFill: Theme.raised.mix(with: Theme.accent, by: 0.14)
        case .text: Theme.text
        case .secondary: Theme.muted
        case .card: Theme.card
        }
    }
}
