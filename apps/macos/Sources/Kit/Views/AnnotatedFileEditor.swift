import AppKit
@preconcurrency import CodeEditSourceEditor
@preconcurrency import CodeEditTextView
import SwiftUI

/// Source text remains a single native document. Notes occupy layout-only gaps.
struct AnnotatedFileEditor: NSViewControllerRepresentable {
    @Environment(\.mica) private var theme
    /// The session's server can't take comments now; saved ones show
    /// without Edit and Delete.
    @Environment(\.sessionReadOnly) private var readOnly
    let document: AnnotationDocument
    var canAnnotate = true
    var wrapLines = false
    var splitAlignment: DiffSplitAlignment?
    var contentHeightChanged: ((CGFloat) -> Void)?
    @Binding var position: SourceEditorState
    let annotations: AnnotationState
    let client: any AnnotationClient
    let session: String
    /// Lines to select and centre once, as a followed link asks.
    var lineReveal: FileLineReveal?
    /// Called once `lineReveal` shows.
    var lineRevealed: ((FileLineReveal) -> Void)?
    /// The tab's find bar, whose matches the editor shows.
    var find: FileFind?

    init(file: WorkspaceFile, position: Binding<SourceEditorState>, annotations: AnnotationState, client: any AnnotationClient, session: String,
         canAnnotate: Bool = true, lineReveal: FileLineReveal? = nil, lineRevealed: ((FileLineReveal) -> Void)? = nil,
         find: FileFind? = nil) {
        self.init(document: AnnotationDocument(file: file), position: position, annotations: annotations, client: client,
                  session: session, canAnnotate: canAnnotate, lineReveal: lineReveal, lineRevealed: lineRevealed, find: find)
    }
    /// A file's text as `document` anchors its annotations: a workspace
    /// file's, or a host file's (ADR 0087).
    init(document: AnnotationDocument, position: Binding<SourceEditorState>, annotations: AnnotationState, client: any AnnotationClient,
         session: String, canAnnotate: Bool = true, lineReveal: FileLineReveal? = nil,
         lineRevealed: ((FileLineReveal) -> Void)? = nil, find: FileFind? = nil) {
        self.document = document; _position = position
        self.annotations = annotations; self.client = client; self.session = session; self.canAnnotate = canAnnotate
        self.lineReveal = lineReveal; self.lineRevealed = lineRevealed; self.find = find
    }
    init(diff: DiffDocument, position: Binding<SourceEditorState>, annotations: AnnotationState, client: any AnnotationClient, session: String, canAnnotate: Bool, contentHeightChanged: ((CGFloat) -> Void)? = nil, wrapLines: Bool = false, splitAlignment: DiffSplitAlignment? = nil) {
        document = AnnotationDocument(diff: diff); _position = position
        self.annotations = annotations; self.client = client; self.session = session; self.canAnnotate = canAnnotate
        self.contentHeightChanged = contentHeightChanged
        self.wrapLines = wrapLines; self.splitAlignment = splitAlignment
    }

    /// Whether lines take new comments now.
    var takesComments: Bool { canAnnotate && !readOnly }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSViewController(context: Context) -> TextViewController {
        let length = document.content.utf16.count
        let cursors = (position.cursorPositions ?? []).map { value in
            let start = min(max(0, value.range.location), length)
            return CursorPosition(range: NSRange(location: start, length: min(value.range.length, length - start)))
        }
        let controller = TextViewController(string: document.content, language: ReadOnlyFileEditor.language(for: document.path),
            configuration: FileEditorTheme.configuration(theme, wrapLines: wrapLines), cursorPositions: cursors,
            highlightProviders: [ArdHighlightProvider.colors(document.path) ? ArdHighlightProvider() : TreeSitterClient()],
            coordinators: [context.coordinator])
        _ = controller.view
        // Unified: two 30 pt number columns and a 16 pt sign column. Side by
        // side: one 34 pt number column and the sign column.
        if document.diff != nil { controller.gutterWidthOverride = document.diff?.side == nil ? 76 : 50 }
        if contentHeightChanged != nil {
            controller.forwardsVerticalScrollToParent = true
            controller.scrollView.hasVerticalScroller = false
            controller.textView.overscrollAmount = 0
        }
        context.coordinator.install(controller)
        controller.scrollView.useKitScrollers(theme)
        if let scroll = position.scrollPosition {
            controller.scrollView.contentView.scroll(to: scroll)
        }
        return controller
    }
    func updateNSViewController(_ controller: TextViewController, context: Context) {
        // Register observable dependencies before deferring the AppKit layout work.
        let _ = (annotations.records, annotations.editor, annotations.pending, annotations.uncertain,
                 annotations.draft, annotations.revealToken)
        let _ = FindSignal(find)
        context.coordinator.parent = self
        context.coordinator.updateFind()
        let configuration = FileEditorTheme.configuration(theme, wrapLines: wrapLines)
        if controller.configuration != configuration { controller.configuration = configuration }
        controller.scrollView.useKitScrollers(theme)
        context.coordinator.schedule()
    }
    static func dismantleNSViewController(_ controller: TextViewController, coordinator: Coordinator) {
        coordinator.destroy()
    }

    @MainActor final class Coordinator: NSObject, @preconcurrency TextViewCoordinator {
        var parent: AnnotatedFileEditor
        weak var controller: TextViewController?
        var hosts: [String: NSHostingView<AnyView>] = [:]
        struct HostConfiguration: Equatable {
            let width: CGFloat
            let theme: MicaTheme
            let note: FileAnnotation?
            let highlighted: Bool
            let readOnly: Bool
        }
        var hostConfigurations: [String: HostConfiguration] = [:]
        var blocks: [(key: String, line: Int, height: CGFloat)] = []
        let gutter = AnnotationGutterOverlay()
        let finder = FileFindPainter()
        var scrollObserver: NSObjectProtocol?
        var frameObserver: NSObjectProtocol?
        var scheduled = false
        var layingOut = false
        var lastReveal: UUID?
        var lastLineReveal: UUID?
        var lastEditor: UUID?
        var flashing: UInt64?
        var lastHeight: CGFloat = 0
        var alignmentPadding: [Int: CGFloat] = [:]
        init(_ parent: AnnotatedFileEditor) { self.parent = parent }
        func prepareCoordinator(controller: TextViewController) { self.controller = controller }
        func install(_ controller: TextViewController) {
            self.controller = controller
            parent.splitAlignment?.register(self)
            controller.textView.layoutManager.didLayoutBlocks = { [weak self] in self?.place() }
            controller.view.addSubview(gutter)
            controller.textView.drawBackground = { [weak self, weak textView = controller.textView] rect in
                MainActor.assumeIsolated {
                    guard let self, let textView else { return }
                    self.gutter.drawRowTints(in: rect, width: textView.bounds.width)
                    self.finder.draw(in: rect)
                }
            }
            finder.attach(controller, drawsBackground: false)
            updateFind()
            gutter.track(controller.scrollView.contentView)
            gutter.onSelect = { [weak self] lines in
                guard let self else { return }
                guard let anchor = self.parent.document.anchor(lines, side: self.gutter.selectionSide) else {
                    self.parent.annotations.report(DiffSelectionError()); return
                }
                self.parent.annotations.begin(anchor: anchor)
                self.schedule()
            }
            SelectionLineComments.register(controller.textView) { [weak self] range in
                self?.commentOnSelection(range)
            }
            controller.scrollView.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                object: controller.scrollView.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let controller = self.controller else { return }
                    self.parent.position = SourceEditorState(cursorPositions: controller.cursorPositions,
                        scrollPosition: controller.scrollView.contentView.bounds.origin)
                    self.schedule()
                }
            }
            controller.scrollView.contentView.postsFrameChangedNotifications = true
            frameObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                object: controller.scrollView.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule() }
            }
            schedule()
        }
        func textViewDidChangeSelection(controller: TextViewController, newPositions: [CursorPosition]) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.controller != nil else { return }
                self.parent.position = SourceEditorState(cursorPositions: newPositions,
                    scrollPosition: controller.scrollView.contentView.bounds.origin)
            }
        }
        /// Has the painter follow the find bar once SwiftUI's update is
        /// over, since it gives the bar the editor's text.
        func updateFind() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.controller != nil else { return }
                self.finder.update(find: self.parent.find, source: self.parent.document.content, theme: self.parent.theme)
            }
        }
        func schedule() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }; self.scheduled = false; self.updateBlocks()
            }
        }
        /// How to begin a line annotation on the lines a selection covers,
        /// as picking them in the gutter does (ADR 0070), or nil when the
        /// editor can't take one now.
        func commentOnSelection(_ range: NSRange) -> (() -> Void)? {
            let state = parent.annotations
            guard parent.takesComments, !state.pending, !state.uncertain, state.editor == nil,
                  let lines = SelectionLineComments.lines(of: range, in: parent.document.content) else { return nil }
            var side = parent.document.diff?.side
            if side == nil, let rows = parent.document.diff?.rows, rows.indices.contains(lines.upperBound) {
                side = rows[lines].allSatisfy { $0.kind == "deletion" } ? "old" : "new"
            }
            let anchor = parent.document.anchor(lines, side: side)
            return { [weak self] in
                guard let self else { return }
                guard let anchor else { state.report(DiffSelectionError()); return }
                state.begin(anchor: anchor)
                self.schedule()
            }
        }
        func destroy() {
            if let textView = controller?.textView { SelectionLineComments.unregister(textView) }
            parent.splitAlignment?.unregister(self)
            if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
            if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
            frameObserver = nil
            scrollObserver = nil
            controller?.textView.layoutManager.didLayoutBlocks = nil
            hosts.values.forEach { $0.removeFromSuperview() }; hosts = [:]
            gutter.stopTracking(); gutter.removeFromSuperview(); controller = nil
        }

        var current: [FileAnnotation] {
            parent.annotations.records.filter { !$0.stale && parent.document.range($0.anchor) != nil }
        }

        func updateBlocks() {
            guard let controller, !layingOut else { return }
            layingOut = true
            defer { layingOut = false }
            let manager = controller.textView.layoutManager!
            let width = max(140, controller.scrollView.contentSize.width - manager.edgeInsets.left - 24)
            var contents: [(String, Int, AnyView)] = []
            let state = parent.annotations
            for note in current where state.editor?.editing != note.id {
                let content = AnnotationNote(annotation: note, edit: { [weak self] in self?.edit(note) }, delete: { [weak self] in
                    guard let self else { return }
                    let client = self.parent.client, session = self.parent.session
                    Task { await state.remove(client: client, session: session, id: note.id) }
                }).overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(parent.theme.accent.opacity(flashing == note.id ? 1 : 0), lineWidth: 1))
                contents.append((String(note.id), parent.document.range(note.anchor)!.upperBound, AnyView(content)))
            }
            if let editor = state.editor, let range = parent.document.range(editor.anchor) {
                contents.append(("editor-" + editor.token.uuidString, range.upperBound,
                    AnyView(AnnotationInput(annotations: state, client: parent.client, session: parent.session, cancel: { [weak self] in
                        state.cancelEditor(); self?.controller?.view.window?.makeFirstResponder(self?.controller?.textView)
                    }, sizeChanged: { [weak self] in self?.schedule() }))))
            }
            let keys = Set(contents.map { $0.0 })
            for key in Array(hosts.keys) where !keys.contains(key) {
                hosts.removeValue(forKey: key)?.removeFromSuperview()
                hostConfigurations.removeValue(forKey: key)
            }
            blocks = []
            var heights: [Int: CGFloat] = [:]
            for (key, line, view) in contents {
                let root = AnyView(view.frame(width: width).environment(\.mica, parent.theme)
                    .environment(\.sessionReadOnly, parent.readOnly))
                let host: NSHostingView<AnyView>
                let configuration = HostConfiguration(width: width, theme: parent.theme,
                    note: current.first { String($0.id) == key }, highlighted: String(flashing ?? 0) == key,
                    readOnly: parent.readOnly)
                if let existing = hosts[key] {
                    host = existing
                    if hostConfigurations[key] != configuration { host.rootView = root }
                }
                else {
                    host = NSHostingView(rootView: root)
                    // Notes live inside the text view, never under window chrome.
                    host.safeAreaRegions = []
                    hosts[key] = host; controller.textView.addSubview(host)
                }
                hostConfigurations[key] = configuration
                let height = max(40, ceil(host.fittingSize.height)) + 16
                host.frame.size = CGSize(width: width, height: height - 16)
                blocks.append((key, line, height)); heights[line, default: 0] += height
            }
            for (line, padding) in alignmentPadding { heights[line, default: 0] += padding }
            manager.blockHeights = heights
            gutter.color = NSColor(parent.theme.accent)
            gutter.symbolColor = NSColor(parent.theme.surface)
            gutter.enabled = parent.takesComments && !state.pending && !state.uncertain && state.editor == nil
            gutter.sourceLineCount = parent.document.content.isEmpty ? 0 : parent.document.content.components(separatedBy: "\n").count - (parent.document.content.hasSuffix("\n") ? 1 : 0)
            gutter.diffRows = parent.document.diff?.rows
            gutter.fixedSide = parent.document.diff?.side
            gutter.surface = NSColor(parent.theme.surface)
            gutter.muted = NSColor(parent.theme.muted)
            gutter.added = NSColor(parent.theme.token("diffAddedBg", fallback: parent.theme.success.opacity(0.10)))
            gutter.removed = NSColor(parent.theme.token("diffRemovedBg", fallback: parent.theme.danger.opacity(0.10)))
            gutter.contextNumber = NSColor(parent.theme.strongBorder)
            gutter.addedNumber = NSColor(parent.theme.success.opacity(0.8))
            gutter.removedNumber = NSColor(parent.theme.danger.opacity(0.8))
            gutter.addedSign = NSColor(parent.theme.success)
            gutter.removedSign = NSColor(parent.theme.danger)
            controller.textView.needsDisplay = true
            // Saved notes mark their lines in the rail; the range being
            // written, or a note just revealed, tints its whole lines.
            gutter.ranges = current.filter { $0.id != flashing }.compactMap { parent.document.range($0.anchor) }
            gutter.activeRanges = current.filter { $0.id == flashing }.compactMap { parent.document.range($0.anchor) }
            if let editor = state.editor, let range = parent.document.range(editor.anchor) {
                gutter.activeRanges.append(range)
            }
            place()
            if let editor = state.editor, lastEditor != editor.token,
               hosts["editor-" + editor.token.uuidString] != nil {
                lastEditor = editor.token
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.parent.annotations.editor?.token == editor.token,
                          let host = self.hosts["editor-" + editor.token.uuidString] else { return }
                    self.scrollToVisible(host.frame.insetBy(dx: 0, dy: -8))
                }
            } else if state.editor == nil { lastEditor = nil }
            revealLines()
            finder.sync()
            if lastReveal != state.revealToken, let id = state.revealed,
               let note = current.first(where: { $0.id == id }), let line = manager.lineStorage.getLine(atIndex: parent.document.range(note.anchor)!.upperBound) {
                lastReveal = state.revealToken; flashing = id
                state.revealed = nil
                let target = hosts[String(id)]?.frame ?? NSRect(x: 0, y: line.yPos, width: 1, height: line.height)
                scrollToVisible(target.insetBy(dx: 0, dy: -8))
                schedule()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    guard let self, self.flashing == id else { return }; self.flashing = nil; self.schedule()
                }
            }
        }
        /// Selects and centres the lines a followed link names, once the
        /// editor is on screen with a size to centre them in.
        func revealLines() {
            guard let controller, let reveal = parent.lineReveal, lastLineReveal != reveal.id,
                  controller.view.window != nil, controller.scrollView.contentView.bounds.height > 0 else { return }
            lastLineReveal = reveal.id
            FileLineRevealer.reveal(reveal.lines, in: controller)
            let done = parent.lineRevealed
            DispatchQueue.main.async { done?(reveal) }
        }
        func scrollToVisible(_ rect: NSRect) {
            guard let controller else { return }
            if parent.contentHeightChanged != nil, let outer = controller.scrollView.enclosingScrollView,
               let document = outer.documentView {
                document.scrollToVisible(document.convert(rect, from: controller.textView))
            } else { controller.textView.scrollToVisible(rect) }
        }
        func place() {
            guard let controller else { return }
            let manager = controller.textView.layoutManager!
            var offsets: [Int: CGFloat] = [:]
            for block in blocks {
                guard let line = manager.lineStorage.getLine(atIndex: block.line), let host = hosts[block.key] else { continue }
                let textHeight = line.height - (manager.blockHeights[block.line] ?? 0)
                host.frame.origin = CGPoint(x: manager.edgeInsets.left + 12,
                    y: line.yPos + textHeight + (offsets[block.line] ?? 0) + 8)
                host.frame.size.height = block.height - 16
                offsets[block.line, default: 0] += block.height
            }
            gutter.manager = manager
            let clip = controller.scrollView.contentView
            let viewport = controller.textView.convert(clip.bounds, from: clip)
            var frame = controller.view.convert(clip.bounds, from: clip)
            // A diff's sign column runs up to the code; a file's rail stops short.
            gutter.railWidth = max(0, manager.edgeInsets.left - (parent.document.diff == nil ? 4 : 0))
            if parent.document.diff == nil { frame.size.width = gutter.railWidth }
            gutter.frame = frame
            gutter.bounds = NSRect(x: 0, y: viewport.minY, width: frame.width, height: frame.height)
            gutter.needsDisplay = true
            parent.splitAlignment?.schedule()
            let height = ceil(manager.estimatedHeight()) + 8
            if parent.document.diff != nil { DiffState.rowHeight = manager.estimateLineHeight() }
            if parent.contentHeightChanged != nil, abs(lastHeight - height) > 0.5 {
                lastHeight = height
                DispatchQueue.main.async { [weak self] in self?.parent.contentHeightChanged?(height) }
            }
        }
        func edit(_ note: FileAnnotation) {
            let state = parent.annotations, client = parent.client, session = parent.session
            Task {
                do {
                    try await state.refresh(client: client, session: session)
                    guard let fresh = state.records.first(where: { $0.id == note.id }), fresh.complete else { return }
                    if fresh.stale { state.inspected = fresh }
                    else { state.begin(anchor: fresh.anchor, editing: fresh); schedule() }
                } catch { state.report(error) }
            }
        }
    }
}

@MainActor final class AnnotationGutterOverlay: NSView {
    weak var manager: TextLayoutManager?
    var ranges: [ClosedRange<Int>] = []
    var activeRanges: [ClosedRange<Int>] = []
    var color = NSColor.controlAccentColor
    var symbolColor = NSColor.textBackgroundColor
    var sourceLineCount = 0
    var railWidth: CGFloat = 0
    var diffRows: [DiffDisplayRow]?
    var fixedSide: String?
    var surface = NSColor.textBackgroundColor
    var muted = NSColor.secondaryLabelColor
    var added = NSColor.systemGreen.withAlphaComponent(0.1)
    var removed = NSColor.systemRed.withAlphaComponent(0.1)
    var contextNumber = NSColor.tertiaryLabelColor
    var addedNumber = NSColor.systemGreen
    var removedNumber = NSColor.systemRed
    var addedSign = NSColor.systemGreen
    var removedSign = NSColor.systemRed
    private(set) var selectionSide: String?
    var enabled = true {
        didSet { if !enabled { hovered = nil; cancelDrag() }; needsDisplay = true }
    }
    var onSelect: ((ClosedRange<Int>) -> Void)?
    private(set) var hovered: Int?
    private(set) var selection: ClosedRange<Int>?
    private var dragStart: Int?
    private var dragEvent: NSEvent?
    private var scrollTimer: Timer?
    private weak var trackedView: NSView?
    private var tracking: NSTrackingArea?
    override var isFlipped: Bool { true }

    func track(_ view: NSView) {
        stopTracking()
        trackedView = view
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self)
        view.addTrackingArea(area); tracking = area
        toolTip = "Add comment · Drag to comment on up to 200 lines"
    }
    func stopTracking() {
        if let tracking { trackedView?.removeTrackingArea(tracking) }
        tracking = nil; trackedView = nil; onSelect = nil; cancelDrag()
    }
    func line(at point: NSPoint) -> Int? {
        guard let manager else { return nil }
        for line in manager.linesStartingAt(point.y, until: point.y + 1) {
            let height = line.height - (manager.blockHeights[line.index] ?? 0)
            if line.index < sourceLineCount && point.y >= line.yPos && point.y < line.yPos + height {
                if let diffRows, diffRows[line.index].oldLine == nil && diffRows[line.index].newLine == nil { return nil }
                return line.index
            }
        }
        return nil
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return enabled && local.x < railWidth && bounds.contains(local) && line(at: local) != nil ? self : nil
    }
    override func scrollWheel(with event: NSEvent) {
        trackedView?.enclosingScrollView?.scrollWheel(with: event)
    }
    override func mouseMoved(with event: NSEvent) {
        hovered = enabled ? line(at: convert(event.locationInWindow, from: nil)) : nil
        updateCursor(with: event)
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }
    func buttonRect(for index: Int) -> NSRect? {
        guard let manager, let line = manager.lineStorage.getLine(atIndex: index) else { return nil }
        let height = line.height - (manager.blockHeights[index] ?? 0)
        let size = min(16, height)
        return NSRect(x: max(0, railWidth - size), y: line.yPos + (min(height, 20) - size) / 2, width: size, height: size)
    }
    override func resetCursorRects() {
        if enabled, let hovered, let rect = buttonRect(for: hovered) {
            addCursorRect(rect, cursor: .pointingHand)
        }
    }
    private func updateCursor(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if enabled, let hovered, buttonRect(for: hovered)?.contains(point) == true { NSCursor.pointingHand.set() }
        else if point.x < railWidth { NSCursor.arrow.set() }
        else { NSCursor.iBeam.set() }
    }
    override func cursorUpdate(with event: NSEvent) { updateCursor(with: event) }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        if dragStart == nil { hovered = nil; needsDisplay = true }
    }
    override func mouseDown(with event: NSEvent) {
        guard enabled, let line = line(at: convert(event.locationInWindow, from: nil)) else { return }
        if let row = diffRows?[line] {
            let point = convert(event.locationInWindow, from: nil)
            selectionSide = fixedSide ?? (row.oldLine == nil ? "new" : row.newLine == nil ? "old" : point.x < 64 ? "old" : "new")
        } else { selectionSide = nil }
        dragStart = line; hovered = line; selection = line...line; needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard dragStart != nil else { return }
        dragEvent = event
        if scrollTimer == nil {
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let event = self.dragEvent else { return }
                    self.updateDrag(with: event)
                }
            }
            scrollTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        updateDrag(with: event)
    }
    private func updateDrag(with event: NSEvent) {
        guard let start = dragStart else { return }
        guard window != nil, !isHiddenOrHasHiddenAncestor else { cancelDrag(); return }
        let scroll = trackedView?.enclosingScrollView
        _ = (scroll?.enclosingScrollView ?? scroll)?.documentView?.autoscroll(with: event)
        if let line = line(at: convert(event.locationInWindow, from: nil)) {
            let end = min(start + 199, max(start - 199, line))
            if let selectionSide, let diffRows, diffRows[end].number(selectionSide) == nil { return }
            hovered = end; selection = min(start, end)...max(start, end); needsDisplay = true
        }
    }
    override func mouseUp(with event: NSEvent) {
        guard dragStart != nil else { return }
        updateDrag(with: event)
        let range = selection
        cancelDrag(); hovered = nil; needsDisplay = true
        if let range, enabled { onSelect?(range) }
    }
    private func cancelDrag() {
        scrollTimer?.invalidate(); scrollTimer = nil; dragEvent = nil
        dragStart = nil; selection = nil
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { cancelDrag(); hovered = nil }
        super.viewWillMove(toWindow: newWindow)
    }
    private func tint(for row: DiffDisplayRow) -> NSColor? {
        switch row.kind {
        case "addition": added
        case "deletion": removed
        case "hunk": muted.withAlphaComponent(0.06)
        default: nil
        }
    }

    /// Fills each added, removed or hunk row across `width`, in the text
    /// view's coordinates. The text view calls this beneath its lines.
    func drawRowTints(in dirtyRect: NSRect, width: CGFloat) {
        guard let manager, let diffRows else { return }
        for line in manager.linesStartingAt(max(0, dirtyRect.minY), until: dirtyRect.maxY) {
            guard diffRows.indices.contains(line.index), let tint = tint(for: diffRows[line.index]) else { continue }
            let height = line.height - (manager.blockHeights[line.index] ?? 0)
            tint.setFill(); NSRect(x: 0, y: line.yPos, width: width, height: height).fill()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let manager else { return }
        if diffRows != nil {
            surface.setFill(); NSRect(x: 0, y: dirtyRect.minY, width: railWidth, height: dirtyRect.height).fill()
        }
        for line in manager.linesStartingAt(max(0, dirtyRect.minY), until: dirtyRect.maxY) {
            let height = line.height - (manager.blockHeights[line.index] ?? 0)
            if let diffRows, diffRows.indices.contains(line.index) {
                let row = diffRows[line.index]
                surface.setFill(); NSRect(x: 0, y: line.yPos, width: railWidth, height: height).fill()
                // The overlay sits above the text, so it tints only the rail;
                // the code area's tint is drawn beneath the text by
                // `drawRowTints`, which keeps opaque theme colours from
                // hiding it.
                if let tint = tint(for: row) {
                    tint.setFill(); NSRect(x: 0, y: line.yPos, width: railWidth, height: height).fill()
                }
                let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                let numberColor = row.kind == "addition" ? addedNumber : row.kind == "deletion" ? removedNumber : contextNumber
                func drawNumber(_ value: Int?, right: CGFloat) {
                    guard let value else { return }
                    let text = NSAttributedString(string: String(value), attributes: [.font: font, .foregroundColor: numberColor])
                    text.draw(at: NSPoint(x: right - text.size().width, y: line.yPos + 2))
                }
                if let fixedSide { drawNumber(row.number(fixedSide), right: 28) }
                else { drawNumber(row.oldLine, right: 24); drawNumber(row.newLine, right: 54) }
                let marker = row.kind == "addition" ? "+" : row.kind == "deletion" ? "−" : ""
                NSAttributedString(string: marker, attributes: [.font: font, .foregroundColor: row.kind == "addition" ? addedSign : removedSign])
                    .draw(at: NSPoint(x: fixedSide == nil ? 60 : 34, y: line.yPos + 2))
            }
            if selection?.contains(line.index) == true || activeRanges.contains(where: { $0.contains(line.index) }) {
                // The lines being commented on tint across the row.
                color.withAlphaComponent(0.16).setFill()
                NSRect(x: 0, y: line.yPos, width: diffRows == nil ? railWidth : bounds.width, height: height).fill()
            } else if ranges.contains(where: { $0.contains(line.index) }) {
                // Lines with saved notes tint their gutter.
                color.withAlphaComponent(0.14).setFill(); NSRect(x: 0, y: line.yPos, width: railWidth, height: height).fill()
            }
            if enabled && hovered == line.index {
                let button = buttonRect(for: line.index)!
                color.setFill(); NSBezierPath(roundedRect: button, xRadius: 3, yRadius: 3).fill()
                symbolColor.setStroke()
                let plus = NSBezierPath(); plus.lineWidth = 1.5
                plus.move(to: NSPoint(x: button.midX - 4, y: button.midY)); plus.line(to: NSPoint(x: button.midX + 4, y: button.midY))
                plus.move(to: NSPoint(x: button.midX, y: button.midY - 4)); plus.line(to: NSPoint(x: button.midX, y: button.midY + 4)); plus.stroke()
            }
        }
    }
}

private struct DiffSelectionError: LocalizedError {
    var errorDescription: String? { "Select up to 200 consecutive lines on the same side of one diff hunk." }
}

/// Keeps both native documents aligned after wrapping and inline-note layout.
@MainActor final class DiffSplitAlignment {
    private weak var old: AnnotatedFileEditor.Coordinator?
    private weak var new: AnnotatedFileEditor.Coordinator?
    private var scheduled = false
    func register(_ coordinator: AnnotatedFileEditor.Coordinator) {
        if coordinator.parent.document.diff?.side == "old" { old = coordinator } else { new = coordinator }
        schedule()
    }
    func unregister(_ coordinator: AnnotatedFileEditor.Coordinator) {
        if old === coordinator { old = nil }
        if new === coordinator { new = nil }
    }
    func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }; self.scheduled = false; self.align()
        }
    }
    private func align() {
        guard let old, let new, let left = old.controller?.textView.layoutManager,
              let right = new.controller?.textView.layoutManager else { return }
        let count = min(left.lineCount, right.lineCount)
        var leftPadding: [Int: CGFloat] = [:], rightPadding: [Int: CGFloat] = [:]
        for index in 0..<count {
            guard let a = left.lineStorage.getLine(atIndex: index), let b = right.lineStorage.getLine(atIndex: index) else { continue }
            let aHeight = a.height - (left.blockHeights[index] ?? 0) + old.blocks.filter { $0.line == index }.reduce(0) { $0 + $1.height }
            let bHeight = b.height - (right.blockHeights[index] ?? 0) + new.blocks.filter { $0.line == index }.reduce(0) { $0 + $1.height }
            let delta = (aHeight - bHeight).rounded()
            if delta > 0 { rightPadding[index] = delta }
            else if delta < 0 { leftPadding[index] = -delta }
        }
        if old.alignmentPadding != leftPadding { old.alignmentPadding = leftPadding; old.schedule() }
        if new.alignmentPadding != rightPadding { new.alignmentPadding = rightPadding; new.schedule() }
    }
}
