import AppKit
import CoreGraphics
import CoreText
import Foundation
import SwiftUI

/// Reusable Kit-owned AppKit view that paints a `TerminalVtGrid` using Core
/// Graphics and Core Text.
///
/// Read-only by default: it never forwards keystrokes or paste to a process,
/// never registers host callbacks, and never steals keyboard focus when opened
/// or updated. Supports mouse selection (drag, double-click word, triple-click
/// line), explicit Copy / Select All, Kit-styled scrolling with pinned-to-bottom
/// follow behavior, and full `GhosttyStyle` text attributes.
@MainActor final class TerminalVtView: NSView, @preconcurrency NSTextInputClient {
    private(set) var grid: TerminalVtGrid?
    private var theme: MicaTheme
    private var fontFamily: String
    private var fontSize: CGFloat
    private var padding = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
    /// Draw the terminal cursor (false for read-only task logs, true for interactive terminals).
    var showsCursor: Bool = false {
        didSet {
            if showsCursor != oldValue { requestDisplay() }
        }
    }
    var onSearchStateChanged: ((VtSearchState) -> Void)?
    var onFindRequested: (() -> Void)?
    /// Optional interactive hooks (nil for read-only task log views).
    var onKeyDown: ((NSEvent) -> Bool)?
    /// Committed keyboard text, never provisional IME text or paste.
    var onTextInput: ((String) -> Void)? {
        didSet { if onTextInput == nil { discardComposition() } }
    }
    private var markedText = NSMutableAttributedString(string: "")
    private var markedSelection = NSRange(location: 0, length: 0)
    private var interpretingEvent: NSEvent?
    private var interpretingComposition = false
    var onPaste: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var onGridResized: ((UInt16, UInt16, UInt16, UInt16) -> Void)?
    var onDropText: ((String) -> Void)?
    /// Returns true if the interactive host consumed the mouse event (e.g. SGR mouse reporting).
    var onMouseEvent: ((VtMouseEvent) -> Bool)?

    private var regularFont: CTFont
    private var boldFont: CTFont
    private var italicFont: CTFont
    private var boldItalicFont: CTFont
    private(set) var cellSize: CGSize = CGSize(width: 7.2, height: 16)
    private var ascent: CGFloat = 12
    private var descent: CGFloat = 4

    /// Stays pinned to the newest output while the user hasn't scrolled away.
    private(set) var pinnedToBottom = true
    private var accumulatedScrollDelta: CGFloat = 0
    private var selectionAnchor: VtGridPoint?
    private var hasSelection = false
    private var lastFrame: [[VtCell]] = []
    private var lastCursor: VtCursor?
    private var lastSearchMatches: [VtSearchMatch] = []
    private var needsSnapshot = true
    private var isOccluded = false
    private var isHoveringScrollbar = false
    private var isDraggingScrollbar = false
    private var scrollbarDragOffset: CGFloat = 0
    private var trackingArea: NSTrackingArea?
    nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []

    init(theme: MicaTheme, fontFamily: String? = nil, fontSize: CGFloat? = nil, grid: TerminalVtGrid? = nil) {
        self.theme = theme
        self.fontFamily = fontFamily ?? "Menlo"
        self.fontSize = fontSize ?? 12
        let base = Self.makeFont(family: self.fontFamily, size: self.fontSize)
        self.regularFont = base
        self.boldFont = Self.fontWithTraits(base, traits: .boldTrait)
        self.italicFont = Self.fontWithTraits(base, traits: .italicTrait)
        self.boldItalicFont = Self.fontWithTraits(base, traits: [.boldTrait, .italicTrait])
        self.grid = grid
        super.init(frame: .zero)
        wantsLayer = true
        recomputeFontMetrics()
        if let grid {
            grid.apply(palette: Self.palette(from: theme))
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    deinit {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func attach(grid: TerminalVtGrid) {
        guard self.grid !== grid else { return }
        discardComposition()
        self.grid = grid
        grid.apply(palette: Self.palette(from: theme))
        updateGridSize()
        refresh()
    }

    func update(theme: MicaTheme, fontFamily: String? = nil, fontSize: CGFloat? = nil) {
        var fontChanged = false
        if let fontFamily, fontFamily != self.fontFamily {
            self.fontFamily = fontFamily
            fontChanged = true
        }
        if let fontSize, abs(fontSize - self.fontSize) > 0.01 {
            self.fontSize = fontSize
            fontChanged = true
        }
        if fontChanged {
            recomputeFontMetrics()
            updateGridSize()
        }

        let themeChanged = theme != self.theme
        if themeChanged {
            self.theme = theme
            grid?.apply(palette: Self.palette(from: theme))
            refresh()
        } else if fontChanged {
            requestDisplay()
        }
    }

    func setAccessibilityDescription(_ label: String) {
        setAccessibilityLabel(label)
    }

    /// Feeds already-filtered display bytes into the attached grid and redraws
    /// when visible. Keeps the viewport pinned to the bottom only if already pinned.
    func appendDisplayBytes(_ bytes: [UInt8]) {
        guard let grid, !bytes.isEmpty else { return }
        let wasPinned = pinnedToBottom
        grid.write(bytes)
        if wasPinned {
            grid.scrollToBottom()
        }
        onSearchStateChanged?(grid.currentSearchState())
        refresh()
    }

    // MARK: - Search

    @discardableResult
    func search(for query: String) -> VtSearchState {
        guard let grid else { return .empty }
        let state = grid.search(for: query)
        pinnedToBottom = grid.scrollbar().isAtBottom
        refresh()
        onSearchStateChanged?(state)
        return state
    }

    @discardableResult
    func searchNext() -> VtSearchState {
        guard let grid else { return .empty }
        let state = grid.searchNext()
        pinnedToBottom = grid.scrollbar().isAtBottom
        refresh()
        onSearchStateChanged?(state)
        return state
    }

    @discardableResult
    func searchPrevious() -> VtSearchState {
        guard let grid else { return .empty }
        let state = grid.searchPrevious()
        pinnedToBottom = grid.scrollbar().isAtBottom
        refresh()
        onSearchStateChanged?(state)
        return state
    }

    func clearSearch() {
        grid?.clearSearch()
        lastSearchMatches = []
        refresh()
        onSearchStateChanged?(.empty)
    }

    func resetContent() {
        discardComposition()
        grid?.reset()
        hasSelection = false
        selectionAnchor = nil
        pinnedToBottom = true
        accumulatedScrollDelta = 0
        lastSearchMatches = []
        onSearchStateChanged?(grid?.currentSearchState() ?? .empty)
        refresh()
    }

    func refresh() {
        needsSnapshot = true
        if !isOccluded && !isHiddenOrHasHiddenAncestor {
            requestDisplay()
        }
    }

    // MARK: - Layout & Lifecycle

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateGridSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObservingWindow()
        if let window {
            let center = NotificationCenter.default
            windowObservers.append(center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncVisibility() }
            })
        }
        syncVisibility()
        updateGridSize()
        refresh()
    }

    override func viewDidHide() {
        discardComposition()
        super.viewDidHide()
        isOccluded = true
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncVisibility()
        refresh()
    }

    private func syncVisibility() {
        let wasOccluded = isOccluded
        isOccluded = !(window?.occlusionState.contains(.visible) ?? true)
        if wasOccluded && !isOccluded {
            refresh()
        }
    }

    private func stopObservingWindow() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers = []
    }

    private func recomputeFontMetrics() {
        let base = Self.makeFont(family: fontFamily, size: fontSize)
        regularFont = base
        boldFont = Self.fontWithTraits(base, traits: .boldTrait)
        italicFont = Self.fontWithTraits(base, traits: .italicTrait)
        boldItalicFont = Self.fontWithTraits(base, traits: [.boldTrait, .italicTrait])

        var glyph: CGGlyph = 0
        var char: UniChar = 0x4D // 'M'
        CTFontGetGlyphsForCharacters(regularFont, &char, &glyph, 1)
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(regularFont, .horizontal, &glyph, &advance, 1)

        let rawAscent = CTFontGetAscent(regularFont)
        let rawDescent = CTFontGetDescent(regularFont)
        let leading = CTFontGetLeading(regularFont)
        ascent = ceil(rawAscent)
        descent = ceil(rawDescent)
        let lineHeight = max(1, ceil(rawAscent + rawDescent + leading) + 2)
        cellSize = CGSize(width: max(1, advance.width), height: lineHeight)
    }

    private static func makeFont(family: String, size: CGFloat) -> CTFont {
        let attrs: [CFString: Any] = [
            kCTFontFamilyNameAttribute: family,
            kCTFontSizeAttribute: size
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
        let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        let resolvedName = CTFontCopyFamilyName(font) as String
        if resolvedName.caseInsensitiveCompare(family) == .orderedSame {
            return font
        }
        return CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    }

    private static func fontWithTraits(_ font: CTFont, traits: CTFontSymbolicTraits) -> CTFont {
        CTFontCreateCopyWithSymbolicTraits(font, CTFontGetSize(font), nil, traits, traits) ?? font
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let hovering = isPointInScrollbarZone(local)
        if hovering != isHoveringScrollbar {
            isHoveringScrollbar = hovering
            requestDisplay()
        }
        if !hovering && !event.modifierFlags.contains(.shift), let onMouseEvent {
            _ = onMouseEvent(VtMouseEvent(kind: .move, button: .none, point: gridPoint(for: event), modifiers: event.modifierFlags))
        }
    }

    override func mouseExited(with event: NSEvent) {
        if isHoveringScrollbar && !isDraggingScrollbar {
            isHoveringScrollbar = false
            requestDisplay()
        }
    }

    private func updateGridSize() {
        guard let grid else { return }
        let usableWidth = max(0, bounds.width - padding.left - padding.right)
        let usableHeight = max(0, bounds.height - padding.top - padding.bottom)
        guard usableWidth > 0, usableHeight > 0 else { return }
        let cols = UInt16(clamping: max(1, Int(floor(usableWidth / cellSize.width))))
        let rows = UInt16(clamping: max(1, Int(floor(usableHeight / cellSize.height))))
        let scale = window?.backingScaleFactor ?? 2
        let cellWPx = UInt32(max(1, Int(round(cellSize.width * scale))))
        let cellHPx = UInt32(max(1, Int(round(cellSize.height * scale))))
        let prevCols = grid.columns
        let prevLines = grid.lines
        grid.resize(
            columns: cols,
            lines: rows,
            cellWidthPx: cellWPx,
            cellHeightPx: cellHPx
        )
        if cols != prevCols || rows != prevLines {
            let widthPx = UInt16(clamping: UInt32(cols) * cellWPx)
            let heightPx = UInt16(clamping: UInt32(rows) * cellHPx)
            onGridResized?(cols, rows, widthPx, heightPx)
        }
        if pinnedToBottom {
            grid.scrollToBottom()
        }
        refresh()
    }

    private func requestDisplay() {
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let bgColor = NSColor(theme.surface).cgColor
        let fgColor = NSColor(theme.text).cgColor
        let selectionColor = NSColor(theme.accent.opacity(theme.dark ? 0.34 : 0.24)).cgColor

        context.setFillColor(bgColor)
        context.fill(bounds)

        if let grid, needsSnapshot {
            if let snapshot = try? grid.frameSnapshot() {
                lastFrame = snapshot.rows
                lastCursor = snapshot.cursor
                lastSearchMatches = grid.visibleSearchMatches()
            }
            needsSnapshot = false
        }

        // Flip text matrix for upright Core Text drawing in a flipped NSView.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)

        // Pass 1: merged cell backgrounds and selection fills (eliminates hairline seams).
        for (rowIndex, row) in lastFrame.enumerated() {
            let y = padding.top + CGFloat(rowIndex) * cellSize.height
            var spanColor: CGColor?
            var spanStartX: CGFloat = 0
            var spanWidth: CGFloat = 0

            func flushBackground() {
                if let spanColor, spanWidth > 0 {
                    context.setFillColor(spanColor)
                    context.fill(CGRect(x: spanStartX, y: y, width: spanWidth, height: cellSize.height))
                }
                spanColor = nil
                spanWidth = 0
            }

            for (colIndex, cell) in row.enumerated() {
                if cell.isSpacerTail { continue }
                let width = cell.isWide ? cellSize.width * 2 : cellSize.width
                let x = padding.left + CGFloat(colIndex) * cellSize.width

                let cellBG: CGColor?
                if cell.style.inverse {
                    cellBG = cell.foreground.map(Self.cgColor) ?? fgColor
                } else if let bg = cell.background {
                    cellBG = Self.cgColor(bg)
                } else {
                    cellBG = nil
                }

                if cellBG == spanColor, spanColor != nil {
                    spanWidth += width
                } else {
                    flushBackground()
                    if let cellBG {
                        spanColor = cellBG
                        spanStartX = x
                        spanWidth = width
                    }
                }
            }
            flushBackground()

            var selStartX: CGFloat?
            var selWidth: CGFloat = 0
            func flushSelection() {
                if let selStartX, selWidth > 0 {
                    context.setFillColor(selectionColor)
                    context.fill(CGRect(x: selStartX, y: y, width: selWidth, height: cellSize.height))
                }
                selStartX = nil
                selWidth = 0
            }
            for (colIndex, cell) in row.enumerated() {
                if cell.isSpacerTail { continue }
                let width = cell.isWide ? cellSize.width * 2 : cellSize.width
                let x = padding.left + CGFloat(colIndex) * cellSize.width
                if cell.selected {
                    if selStartX == nil { selStartX = x }
                    selWidth += width
                } else {
                    flushSelection()
                }
            }
            flushSelection()
        }

        if !lastSearchMatches.isEmpty {
            let matchColor = NSColor(theme.accent.opacity(theme.dark ? 0.24 : 0.18)).cgColor
            let activeMatchColor = NSColor(theme.accent.opacity(theme.dark ? 0.56 : 0.42)).cgColor
            let maxCol = max(0, (lastFrame.first?.count ?? 1) - 1)
            for match in lastSearchMatches {
                context.setFillColor(match.isSelected ? activeMatchColor : matchColor)
                for row in match.start.row...match.end.row {
                    let startCol = (row == match.start.row) ? match.start.column : 0
                    let endCol = (row == match.end.row) ? match.end.column : maxCol
                    guard endCol >= startCol else { continue }
                    let rect = CGRect(
                        x: padding.left + CGFloat(startCol) * cellSize.width,
                        y: padding.top + CGFloat(row) * cellSize.height,
                        width: CGFloat(endCol - startCol + 1) * cellSize.width,
                        height: cellSize.height
                    )
                    context.fill(rect)
                }
            }
        }

        // Pass 2: glyphs, underlines, and strikethroughs.
        for (rowIndex, row) in lastFrame.enumerated() {
            let y = padding.top + CGFloat(rowIndex) * cellSize.height
            let baselineY = y + ascent
            for (colIndex, cell) in row.enumerated() {
                if cell.isSpacerTail || cell.style.invisible { continue }
                let x = padding.left + CGFloat(colIndex) * cellSize.width
                let width = cell.isWide ? cellSize.width * 2 : cellSize.width

                var cellFG: CGColor
                if cell.style.inverse {
                    cellFG = cell.background.map(Self.cgColor) ?? bgColor
                } else {
                    cellFG = cell.foreground.map(Self.cgColor) ?? fgColor
                }
                if cell.style.faint {
                    cellFG = cellFG.copy(alpha: 0.55) ?? cellFG
                }

                if !cell.text.isEmpty {
                    let cellRect = CGRect(x: x, y: y, width: width, height: cellSize.height)
                    let scale = window?.backingScaleFactor ?? 2
                    if !TerminalVtBoxDrawing.draw(text: cell.text, in: cellRect, color: cellFG, context: context, scale: scale) {
                        let font = font(for: cell.style)
                        let attr = NSAttributedString(string: cell.text, attributes: [
                            NSAttributedString.Key(kCTFontAttributeName as String): font,
                            NSAttributedString.Key(kCTForegroundColorAttributeName as String): cellFG
                        ])
                        let line = CTLineCreateWithAttributedString(attr)
                        context.textPosition = CGPoint(x: x, y: baselineY)
                        CTLineDraw(line, context)
                    }
                }

                if cell.style.underline {
                    context.setFillColor(cellFG)
                    context.fill(CGRect(x: x, y: baselineY + 2, width: width, height: 1))
                }
                if cell.style.strikethrough {
                    context.setFillColor(cellFG)
                    context.fill(CGRect(x: x, y: y + cellSize.height * 0.5, width: width, height: 1))
                }
            }
        }

        if showsCursor, let cursor = lastCursor {
            drawCursor(cursor, in: context)
        }
        if hasMarkedText() {
            let origin = compositionRect().origin
            let text = NSMutableAttributedString(attributedString: markedText)
            text.addAttributes([
                NSAttributedString.Key(kCTFontAttributeName as String): regularFont,
                .foregroundColor: NSColor(theme.text),
                .backgroundColor: NSColor(theme.surface),
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ], range: NSRange(location: 0, length: text.length))
            text.draw(at: origin)
        }
        drawScrollbar(in: context)
    }

    private func drawCursor(_ cursor: VtCursor, in context: CGContext) {
        let col = cursor.wideTail ? max(0, cursor.column - 1) : cursor.column
        let x = padding.left + CGFloat(col) * cellSize.width
        let y = padding.top + CGFloat(cursor.row) * cellSize.height
        let width = (cursor.wideTail || (cursor.row < lastFrame.count && col < lastFrame[cursor.row].count && lastFrame[cursor.row][col].isWide))
            ? cellSize.width * 2
            : cellSize.width
        let rect = CGRect(x: x, y: y, width: width, height: cellSize.height)
        let color = NSColor(theme.accent.opacity(0.85)).cgColor
        context.setFillColor(color)
        context.setStrokeColor(color)

        switch cursor.style {
        case .bar:
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height))
        case .underline:
            context.fill(CGRect(x: rect.minX, y: rect.maxY - 2, width: rect.width, height: 2))
        case .blockHollow:
            context.setLineWidth(1)
            context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
        case .block:
            context.setFillColor(NSColor(theme.accent.opacity(0.35)).cgColor)
            context.fill(rect)
        }
    }

    private func scrollbarThumbRect(for scrollbar: VtScrollbar) -> CGRect? {
        guard scrollbar.isScrollable, scrollbar.total > 0 else { return nil }
        let trackInset: CGFloat = 3
        let active = isHoveringScrollbar || isDraggingScrollbar
        let thumbWidth: CGFloat = active ? 9 : 6
        let trackHeight = max(0, bounds.height - trackInset * 2)
        guard trackHeight > 12 else { return nil }

        let visibleFraction = CGFloat(scrollbar.len) / CGFloat(scrollbar.total)
        let thumbHeight = max(24, trackHeight * visibleFraction)
        let maxOffset = max(1, scrollbar.total - scrollbar.len)
        let progress = CGFloat(scrollbar.offset) / CGFloat(maxOffset)
        let thumbY = trackInset + (trackHeight - thumbHeight) * progress
        let thumbX = bounds.width - trackInset - thumbWidth
        return CGRect(x: thumbX, y: thumbY, width: thumbWidth, height: thumbHeight)
    }

    private func isPointInScrollbarZone(_ point: NSPoint) -> Bool {
        guard let scrollbar = grid?.scrollbar(), scrollbar.isScrollable else { return false }
        return point.x >= bounds.width - 18
    }

    private func drawScrollbar(in context: CGContext) {
        guard let scrollbar = grid?.scrollbar(), let rect = scrollbarThumbRect(for: scrollbar) else { return }
        let active = isHoveringScrollbar || isDraggingScrollbar
        let path = CGPath(roundedRect: rect, cornerWidth: rect.width / 2, cornerHeight: rect.width / 2, transform: nil)
        context.addPath(path)
        let opacity: CGFloat = active ? 0.9 : (theme.dark ? 0.55 : 0.45)
        context.setFillColor(NSColor(theme.muted.opacity(opacity)).cgColor)
        context.fillPath()
    }

    private func font(for style: VtCellStyle) -> CTFont {
        switch (style.bold, style.italic) {
        case (true, true): boldItalicFont
        case (true, false): boldFont
        case (false, true): italicFont
        case (false, false): regularFont
        }
    }

    // MARK: - Scrolling

    override func scrollWheel(with event: NSEvent) {
        guard let grid else { return super.scrollWheel(with: event) }

        if !event.modifierFlags.contains(.shift), let onMouseEvent {
            let pixelDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * cellSize.height
            accumulatedScrollDelta += pixelDelta
            let wholeRows = Int(accumulatedScrollDelta / cellSize.height)
            if wholeRows != 0 {
                let kind: VtMouseEvent.Kind = wholeRows > 0 ? .scrollUp : .scrollDown
                let count = min(abs(wholeRows), 5)
                var consumed = false
                for _ in 0..<count {
                    if onMouseEvent(VtMouseEvent(kind: kind, button: .none, point: gridPoint(for: event), modifiers: event.modifierFlags)) {
                        consumed = true
                    }
                }
                if consumed {
                    accumulatedScrollDelta -= CGFloat(wholeRows) * cellSize.height
                    return
                }
                accumulatedScrollDelta -= CGFloat(wholeRows) * cellSize.height
                let scrollbar = grid.scrollbar()
                if scrollbar.isScrollable {
                    grid.scroll(deltaRows: -wholeRows)
                    pinnedToBottom = grid.scrollbar().isAtBottom
                    refresh()
                }
            }
            return
        }

        let scrollbar = grid.scrollbar()
        guard scrollbar.isScrollable else { return }

        let pixelDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * cellSize.height
        accumulatedScrollDelta += pixelDelta
        let wholeRows = Int(accumulatedScrollDelta / cellSize.height)
        guard wholeRows != 0 else { return }
        accumulatedScrollDelta -= CGFloat(wholeRows) * cellSize.height

        // Positive deltaY scrolls up (negative row delta in Ghostty).
        grid.scroll(deltaRows: -wholeRows)
        pinnedToBottom = grid.scrollbar().isAtBottom
        refresh()
    }

    // MARK: - Focus & Selection (read-only: no input forwarding)

    /// Never steals focus on open; accepts responder only when clicked so the
    /// user can copy selected text with ⌘C.
    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        let scrollbarWidth: CGFloat = (grid?.scrollbar().isScrollable == true) ? 18 : 0
        let textRect = NSRect(x: 0, y: 0, width: max(0, bounds.width - scrollbarWidth), height: bounds.height)
        addCursorRect(textRect, cursor: .iBeam)
        if scrollbarWidth > 0 {
            addCursorRect(NSRect(x: textRect.maxX, y: 0, width: scrollbarWidth, height: bounds.height), cursor: .arrow)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let grid else { return }
        let local = convert(event.locationInWindow, from: nil)
        let scrollbar = grid.scrollbar()
        if isPointInScrollbarZone(local), let thumb = scrollbarThumbRect(for: scrollbar) {
            isDraggingScrollbar = true
            if thumb.contains(local) {
                scrollbarDragOffset = local.y - thumb.minY
            } else {
                scrollbarDragOffset = thumb.height / 2
                scrollToTrackY(local.y - scrollbarDragOffset, scrollbar: scrollbar, thumbHeight: thumb.height)
            }
            refresh()
            return
        }

        let point = gridPoint(for: event)
        if !event.modifierFlags.contains(.shift),
           let onMouseEvent,
           onMouseEvent(VtMouseEvent(kind: .press, button: .left, point: point, modifiers: event.modifierFlags)) {
            return
        }

        if event.clickCount == 3 {
            let maxCol = max(0, Int(grid.columns) - 1)
            grid.setSelection(from: VtGridPoint(column: 0, row: point.row),
                              to: VtGridPoint(column: maxCol, row: point.row))
            hasSelection = true
            selectionAnchor = nil
        } else if event.clickCount == 2 {
            grid.selectWord(at: point)
            hasSelection = grid.selectedText() != nil
            selectionAnchor = nil
        } else {
            selectionAnchor = point
            grid.clearSelection()
            hasSelection = false
        }
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grid else { return }
        if isDraggingScrollbar {
            let local = convert(event.locationInWindow, from: nil)
            let scrollbar = grid.scrollbar()
            if let thumb = scrollbarThumbRect(for: scrollbar) {
                scrollToTrackY(local.y - scrollbarDragOffset, scrollbar: scrollbar, thumbHeight: thumb.height)
            }
            refresh()
            return
        }
        if !event.modifierFlags.contains(.shift),
           let onMouseEvent,
           onMouseEvent(VtMouseEvent(kind: .drag, button: .left, point: gridPoint(for: event), modifiers: event.modifierFlags)) {
            return
        }
        guard let anchor = selectionAnchor else { return }
        let current = gridPoint(for: event)
        grid.setSelection(from: anchor, to: current)
        hasSelection = true
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        selectionAnchor = nil
        if isDraggingScrollbar {
            isDraggingScrollbar = false
            isHoveringScrollbar = isPointInScrollbarZone(convert(event.locationInWindow, from: nil))
            requestDisplay()
            return
        }
        if !event.modifierFlags.contains(.shift), let onMouseEvent {
            _ = onMouseEvent(VtMouseEvent(kind: .release, button: .left, point: gridPoint(for: event), modifiers: event.modifierFlags))
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if !event.modifierFlags.contains(.shift),
           let onMouseEvent,
           onMouseEvent(VtMouseEvent(kind: .press, button: .right, point: gridPoint(for: event), modifiers: event.modifierFlags)) {
            return
        }
        super.rightMouseDown(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        if !event.modifierFlags.contains(.shift),
           let onMouseEvent,
           onMouseEvent(VtMouseEvent(kind: .release, button: .right, point: gridPoint(for: event), modifiers: event.modifierFlags)) {
            return
        }
        super.rightMouseUp(with: event)
    }

    private func scrollToTrackY(_ topY: CGFloat, scrollbar: VtScrollbar, thumbHeight: CGFloat) {
        guard let grid, scrollbar.total > scrollbar.len else { return }
        let trackInset: CGFloat = 3
        let usable = max(1, bounds.height - trackInset * 2 - thumbHeight)
        let progress = min(1, max(0, (topY - trackInset) / usable))
        let maxOffset = scrollbar.total - scrollbar.len
        let targetRow = UInt64(round(progress * Double(maxOffset)))
        grid.scroll(toRow: targetRow)
        pinnedToBottom = grid.scrollbar().isAtBottom
    }

    private func gridPoint(for event: NSEvent) -> VtGridPoint {
        let local = convert(event.locationInWindow, from: nil)
        let col = Int(floor((local.x - padding.left) / cellSize.width))
        let row = Int(floor((local.y - padding.top) / cellSize.height))
        let maxCol = max(0, Int(grid?.columns ?? 1) - 1)
        let maxRow = max(0, Int(grid?.lines ?? 1) - 1)
        return VtGridPoint(column: min(max(0, col), maxCol), row: min(max(0, row), maxRow))
    }

    // MARK: - Edit Menu

    @objc func copy(_ sender: Any?) {
        guard let text = grid?.selectedText(), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc override func selectAll(_ sender: Any?) {
        guard let grid else { return }
        grid.selectAll()
        hasSelection = true
        refresh()
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        onFindRequested?()
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { onFocusChanged?(true) }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result {
            discardComposition()
            onFocusChanged?(false)
        }
        return result
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "f" {
            onFindRequested?()
            return
        }
        guard onTextInput != nil, !event.modifierFlags.contains(.command) else {
            if let onKeyDown, onKeyDown(event) { return }
            super.keyDown(with: event)
            return
        }
        // Keep terminal control / Meta / special-key encoding when not composing.
        // While composing, the input method owns even Return, Escape and arrows.
        let specialKeys: Set<UInt16> = [36, 76, 48, 51, 53, 117, 126, 125, 124, 123,
                                       115, 119, 116, 121, 122, 120, 99, 118, 96,
                                       97, 98, 100, 101, 109, 103, 111]
        if !hasMarkedText(),
           (event.modifierFlags.contains(.control) || event.modifierFlags.contains(.option)
            || specialKeys.contains(event.keyCode)),
           onKeyDown?(event) == true { return }
        interpretingEvent = event
        interpretingComposition = hasMarkedText()
        defer {
            interpretingEvent = nil
            interpretingComposition = false
        }
        interpretKeyEvents([event])
    }

    // MARK: - Native text input

    func hasMarkedText() -> Bool { markedText.length > 0 }

    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange {
        hasMarkedText() ? markedSelection : NSRange(location: 0, length: 0)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard onTextInput != nil else { return }
        let text: NSAttributedString
        if let attributed = string as? NSAttributedString {
            text = attributed
        } else if let plain = string as? String {
            text = NSAttributedString(string: plain)
        } else { return }
        if interpretingEvent != nil { interpretingComposition = true }
        // The only editable document is the local preedit buffer, not terminal output.
        if replacementRange.location != NSNotFound,
           replacementRange.location <= markedText.length,
           replacementRange.length <= markedText.length - replacementRange.location {
            markedText.replaceCharacters(in: replacementRange, with: text)
        } else {
            markedText = NSMutableAttributedString(attributedString: text)
        }
        let start = min(selectedRange.location, markedText.length)
        markedSelection = NSRange(location: start, length: min(selectedRange.length, markedText.length - start))
        requestDisplay()
        inputContext?.invalidateCharacterCoordinates()
    }

    func unmarkText() {
        markedText = NSMutableAttributedString(string: "")
        markedSelection = NSRange(location: 0, length: 0)
        requestDisplay()
    }

    private func discardComposition() {
        unmarkText()
        inputContext?.discardMarkedText()
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard let onTextInput else { return }
        let text = (string as? NSAttributedString)?.string ?? (string as? String)
        guard let text else { return }
        unmarkText()
        if !text.isEmpty { onTextInput(text) }
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.location != NSNotFound, range.location <= markedText.length else {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return nil
        }
        let result = NSRange(location: range.location, length: min(range.length, markedText.length - range.location))
        actualRange?.pointee = result
        return markedText.attributedSubstring(from: result)
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    private func compositionRect() -> NSRect {
        let cursor = (try? grid?.frameSnapshot())?.cursor ?? lastCursor
        return NSRect(
            x: padding.left + CGFloat(cursor?.column ?? 0) * cellSize.width,
            y: padding.top + CGFloat(cursor?.row ?? 0) * cellSize.height,
            width: cellSize.width, height: cellSize.height
        )
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = hasMarkedText() ? markedRange() : NSRange(location: 0, length: 0)
        let rect = convert(compositionRect(), to: nil)
        return window?.convertToScreen(rect) ?? rect
    }

    override func doCommand(by selector: Selector) {
        // A preedit command must never leak Return / Escape / arrows into the PTY,
        // even if an earlier callback in this same event already committed it.
        if interpretingComposition || hasMarkedText() {
            if selector == #selector(NSResponder.cancelOperation(_:)) { discardComposition() }
            return
        }
        if let interpretingEvent { _ = onKeyDown?(interpretingEvent) }
    }

    @objc func paste(_ sender: Any?) {
        if let onPaste {
            onPaste()
        }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        onDropText != nil ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let onDropText,
              let text = sender.draggingPasteboard.terminalText(),
              !text.isEmpty else { return false }
        onDropText(text)
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let copyItem = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "c")
        copyItem.isEnabled = hasSelection
        menu.addItem(copyItem)
        menu.addItem(NSMenuItem(title: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "a"))
        return menu
    }

    // MARK: - Accessibility

    override func accessibilityValue() -> Any? {
        lastFrame.map { row in
            row.compactMap { $0.isSpacerTail ? nil : ($0.text.isEmpty ? " " : $0.text) }
                .joined()
                .replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        }
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Color Helpers

    private static func cgColor(_ rgb: VtRGB) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb.r) / 255, green: CGFloat(rgb.g) / 255, blue: CGFloat(rgb.b) / 255, alpha: 1)
    }

    static func palette(from theme: MicaTheme) -> VtPalette {
        VtPalette(
            foreground: rgb(NSColor(theme.text), fallback: VtRGB(r: 230, g: 230, b: 230)),
            background: rgb(NSColor(theme.surface), fallback: VtRGB(r: 24, g: 24, b: 24)),
            cursor: rgb(NSColor(theme.token("cursor", fallback: theme.text)), fallback: VtRGB(r: 230, g: 230, b: 230)),
            ansi16: ansi16(from: theme)
        )
    }

    /// Derives the 16-color ANSI palette directly from the active `MicaTheme`
    /// so custom `~/.kit/themes/` overrides apply consistently inside terminal tabs.
    static func ansi16(from theme: MicaTheme) -> [VtRGB] {
        let dark = theme.dark
        let black = dark ? theme.hover : theme.text
        let red = theme.danger
        let green = theme.success
        let yellow = theme.warning
        let blue = theme.accent
        let magenta = theme.token(
            "subagentText",
            fallback: theme.syntax("keyword", fallback: MicaTheme.oklch(dark ? 0.78 : 0.46, 0.16, 315))
        )
        let cyan = theme.token(
            "reviewText",
            fallback: theme.syntax("type", fallback: MicaTheme.oklch(dark ? 0.79 : 0.45, 0.13, 200))
        )
        let white = dark
            ? theme.text.mix(with: theme.surface, by: 0.15)
            : theme.muted.mix(with: theme.surface, by: 0.15)

        func brighten(_ color: Color) -> Color {
            color.mix(with: dark ? .white : theme.text, by: 0.22)
        }

        let colors: [Color] = [
            black, red, green, yellow, blue, magenta, cyan, white,
            theme.muted,
            brighten(red), brighten(green), brighten(yellow),
            brighten(blue), brighten(magenta), brighten(cyan),
            theme.text,
        ]
        return colors.map { rgb(NSColor($0), fallback: VtRGB(r: 200, g: 200, b: 200)) }
    }

    private static func rgb(_ color: NSColor, fallback: VtRGB) -> VtRGB {
        guard let converted = color.usingColorSpace(.sRGB) else { return fallback }
        return VtRGB(
            r: UInt8(clamping: Int(round(converted.redComponent * 255))),
            g: UInt8(clamping: Int(round(converted.greenComponent * 255))),
            b: UInt8(clamping: Int(round(converted.blueComponent * 255)))
        )
    }
}
