import AppKit
import KitDictation
import KitMermaid
import KitMermaidScene
import SwiftUI

/// What a diagram's annotations need from where it's shown: the session's
/// waiting annotations, to mark their parts and add to them.
struct DiagramAnnotationContext {
    let draft: DiagramAnnotationDraft
}

extension EnvironmentValues {
    /// The session's diagram annotations, where diagrams can be annotated.
    @Entry var diagramAnnotations: DiagramAnnotationContext? = nil
}

/// Annotate mode over a drawn diagram, in the diagram's own points: the
/// pointer outlines the part a click would pick, a click picks it and opens
/// a comment box beside it, and parts with a waiting annotation carry a
/// mark. Outside the mode only the marks show, and the layer takes no
/// clicks.
struct DiagramAnnotationLayer: View {
    @Environment(\.mica) private var theme
    /// The session's server can't take comments now: the marks stay, and
    /// annotate mode takes no clicks until it can.
    @Environment(\.sessionReadOnly) private var readOnly
    let source: String
    /// The drawn diagram, which knows where its parts are.
    let graphic: MermaidGraphic
    @Bindable var annotator: DiagramAnnotator
    let draft: DiagramAnnotationDraft
    var tracksViewport = false
    @State private var popover = AnchoredPopover()
    @State private var anchor = DiagramAnchor()

    init(source: String, graphic: MermaidGraphic, annotator: DiagramAnnotator, draft: DiagramAnnotationDraft,
         tracksViewport: Bool = false) {
        self.source = source
        self.graphic = graphic
        _annotator = Bindable(annotator)
        self.draft = draft
        self.tracksViewport = tracksViewport
    }

    private var size: CGSize { graphic.size }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(draft.parts(of: source), id: \.self) { part in
                mark(graphic.highlight(part))
            }
            if annotator.annotating {
                if let hovered = annotator.hovered, hovered != annotator.selected {
                    highlight(graphic.highlight(hovered), picked: false)
                }
                if let selected = annotator.selected {
                    highlight(graphic.highlight(selected), picked: true)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(annotator.annotating && !readOnly)
        .overlay {
            DiagramPointerBridge(anchor: anchor, enabled: annotator.annotating && !readOnly,
                                 hover: { annotator.hover($0.flatMap(part(at:))) },
                                 pick: { annotator.click(part(at: $0)) },
                                 moved: tracksViewport ? { moveComment() } : nil)
        }
        .onChange(of: annotator.selected) { presentComment() }
        .onChange(of: readOnly) { if readOnly { popover.dismiss() } }
        .onDisappear { popover.dismiss() }
        .accessibilityHidden(!annotator.annotating)
    }

    /// The comment box on the picked part, as the app's other popovers
    /// open: a flat card below the part, or above it near the screen's
    /// bottom. Closing it, by Esc or a click elsewhere, lets go of the part.
    private func presentComment() {
        guard !readOnly, let selected = annotator.selected else { popover.dismiss(); return }
        let bounds = graphic.highlight(selected).bounds
        guard let frame = anchor.screenFrame(of: bounds), let window = anchor.view?.window else { return }
        let roomBelow = frame.minY - (window.screen?.visibleFrame.minY ?? 0)
        let annotator = annotator, draft = draft, source = source
        let content = DiagramCommentBox(annotator: annotator, summary: summary(selected),
                                        add: { annotator.commit(to: draft, source: source) })
            .popoverCard(theme)
        popover.show(anchor: frame, parent: window, edge: roomBelow < Self.roomForComment ? .above : .below,
                     content: content) {
            if annotator.selected == selected { annotator.deselect() }
        }
    }

    private func moveComment() {
        guard popover.isOpen, let selected = annotator.selected, let view = anchor.view, let window = view.window,
              let frame = anchor.screenFrame(of: graphic.highlight(selected).bounds) else { return }
        let visible = window.convertToScreen(view.convert(view.visibleRect, to: nil))
        guard visible.intersects(frame) else { popover.dismiss(); return }
        let clipped = frame.intersection(visible)
        let roomBelow = clipped.minY - (window.screen?.visibleFrame.minY ?? 0)
        popover.reanchor(to: clipped, edge: roomBelow < Self.roomForComment ? .above : .below)
    }

    /// The space below a part that the comment box needs to open there.
    static let roomForComment: CGFloat = 180

    private func part(at point: CGPoint) -> Part? {
        graphic.part(at: point)
    }

    private func summary(_ part: Part) -> String {
        (try? DiagramAnnotationText.summary(source, part)) ?? ""
    }

    /// The part the pointer is over, outlined; the picked part, outlined
    /// more strongly over a wash.
    private func highlight(_ highlight: MermaidHighlight, picked: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            highlight.linePath.stroke(theme.accent.opacity(picked ? 0.55 : 0.35),
                                      style: StrokeStyle(lineWidth: picked ? 5 : 4, lineCap: .round, lineJoin: .round))
            if picked { highlight.boxPath.fill(theme.accent.opacity(0.1)) }
            highlight.boxPath.stroke(theme.accent, lineWidth: picked ? 1.5 : 1)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    /// A part with a waiting annotation: a small accent dot at its top
    /// right.
    private func mark(_ highlight: MermaidHighlight) -> some View {
        Circle().fill(theme.accent)
            .overlay(Circle().strokeBorder(theme.raised, lineWidth: 1.5))
            .frame(width: 9, height: 9)
            .offset(x: highlight.bounds.maxX - 5, y: highlight.bounds.minY - 4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Where a diagram's annotation layer is on screen, for the comment box to
/// open beside a part.
@MainActor final class DiagramAnchor {
    weak var view: NSView?

    /// rect, in the layer's points from its top left, on screen.
    func screenFrame(of rect: CGRect) -> NSRect? {
        guard let view, let window = view.window else { return nil }
        let local = NSRect(x: rect.minX, y: view.isFlipped ? rect.minY : view.bounds.height - rect.maxY,
                           width: rect.width, height: rect.height)
        return window.convertToScreen(view.convert(local, to: nil))
    }
}

private struct DiagramPointerBridge: NSViewRepresentable {
    let anchor: DiagramAnchor
    let enabled: Bool
    let hover: (CGPoint?) -> Void
    let pick: (CGPoint) -> Void
    let moved: (() -> Void)?

    func makeNSView(context: Context) -> DiagramPointerView {
        let view = DiagramPointerView()
        configure(view)
        return view
    }

    func updateNSView(_ view: DiagramPointerView, context: Context) { configure(view) }

    private func configure(_ view: DiagramPointerView) {
        anchor.view = view
        view.enabled = enabled
        view.hover = hover
        view.pick = pick
        view.moved = moved
    }
}

/// Convert native events into unscaled, top-left diagram points. SwiftUI's
/// gesture locations in a hosted view don't follow NSScrollView magnification.
final class DiagramPointerView: NSView {
    var enabled = false
    var hover: ((CGPoint?) -> Void)?
    var pick: ((CGPoint) -> Void)?
    var moved: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var mouseDownPoint: CGPoint?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        enabled ? super.hitTest(point) : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { if enabled { hover?(nil) } }

    override func mouseMoved(with event: NSEvent) {
        if enabled { hover?(diagramPoint(event.locationInWindow)) }
    }

    override func mouseDown(with event: NSEvent) { mouseDownPoint = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        if let down = mouseDownPoint, hypot(event.locationInWindow.x - down.x, event.locationInWindow.y - down.y) > 4 {
            mouseDownPoint = nil
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil }
        guard enabled, mouseDownPoint != nil, let point = diagramPoint(event.locationInWindow) else { return }
        pick?(point)
    }

    private func diagramPoint(_ windowPoint: CGPoint) -> CGPoint? {
        let point = convert(windowPoint, from: nil)
        return visibleRect.contains(point) ? point : nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let notifications = NotificationCenter.default
        notifications.removeObserver(self)
        guard window != nil, moved != nil else { return }
        var ancestor = superview
        while let view = ancestor {
            if let clip = view as? NSClipView {
                clip.postsBoundsChangedNotifications = true
                notifications.addObserver(self, selector: #selector(viewportMoved),
                                          name: NSView.boundsDidChangeNotification, object: clip)
            }
            ancestor = view.superview
        }
    }

    @objc private func viewportMoved() { moved?() }
}

/// The comment box on a picked part: what it is, the comment, which can
/// be dictated, and Comment to add it to the message.
struct DiagramCommentBox: View {
    @Environment(\.mica) private var theme
    @Bindable var annotator: DiagramAnnotator
    let summary: String
    let add: () -> Void
    @State private var focused = false
    @State private var focusRequest = 0
    @State private var ownDictation = DictationSlot()
    @Environment(\.dictationSlot) private var givenDictation

    static let width: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(summary)
                .font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
                .lineLimit(2).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            DictatedCommentField(text: $annotator.comment, focused: $focused, focusRequest: focusRequest,
                                 prompt: "Comment on this part…",
                                 accessibilityLabel: "Comment on the selected part", submit: submit,
                                 cancel: { annotator.deselect() })
                .environment(\.dictationSlot, dictationSlot)
            if #available(macOS 26, *), dictation.hasNotice { DictationNotice(dictation: dictation) }
            HStack(spacing: 8) {
                Spacer(minLength: 4)
                Button("Cancel") { annotator.deselect() }.buttonStyle(SmallButtonStyle(bordered: true))
                Button("Comment", action: submit)
                    .buttonStyle(SmallButtonStyle(prominent: true))
                    .disabled(empty || dictating)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(width: Self.width)
        .background(theme.surface)
        .onAppear { focusRequest += 1 }
        .onDisappear { dictationSlot.reset() }
    }

    private var empty: Bool { annotator.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submit() {
        guard !empty, !dictating else { return }
        add()
    }

    private var dictationSlot: DictationSlot { givenDictation ?? ownDictation }

    @available(macOS 26, *)
    private var dictation: Dictation { dictationSlot.dictation }

    private var dictating: Bool {
        if #available(macOS 26, *) { return dictation.isActive }
        return false
    }
}

/// The button that turns a diagram's Annotate mode on and off, as a card's
/// or pane's header shows it.
struct DiagramAnnotateButton: View {
    @Environment(\.mica) private var theme
    /// The session's server can't take comments now.
    @Environment(\.sessionReadOnly) private var readOnly
    let annotator: DiagramAnnotator
    var margin: CGFloat = 0

    var body: some View {
        Button(annotator.annotating ? "Done" : "Annotate", icon: .cursorClick, size: 10, margin: margin) {
            annotator.toggle()
        }
        .buttonStyle(HoverFillButtonStyle(margin: margin))
        .disabled(readOnly && !annotator.annotating)
        .font(.kit(size: 10))
        .foregroundStyle(annotator.annotating ? theme.accent : theme.muted)
        .help(annotator.annotating ? "Stop annotating" : "Annotate parts of the diagram")
        .accessibilityLabel(annotator.annotating ? "Stop annotating the diagram" : "Annotate the diagram")
    }
}
