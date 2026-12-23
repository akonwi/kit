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
@MainActor final class TerminalVtView: NSView {
    private(set) var grid: TerminalVtGrid?
    private var theme: MicaTheme
    private var fontSize: CGFloat = 12
    private var padding = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

    private var regularFont: CTFont
    private var boldFont: CTFont
    private var italicFont: CTFont
    private var boldItalicFont: CTFont
    private var cellSize: CGSize = CGSize(width: 7.2, height: 16)
    private var ascent: CGFloat = 12
    private var descent: CGFloat = 4

    /// Stays pinned to the newest output while the user hasn't scrolled away.
    private(set) var pinnedToBottom = true
    private var accumulatedScrollDelta: CGFloat = 0
    private var selectionAnchor: VtGridPoint?
    private var hasSelection = false
    private var lastFrame: [[VtCell]] = []
    private var needsSnapshot = true
    private var isOccluded = false
    nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []

    /// Accessibility summary updated after draws / ingestion.
    private var accessibilityText: String = ""

    init(theme: MicaTheme, fontSize: CGFloat = 12, grid: TerminalVtGrid? = nil) {
        self.theme = theme
        self.fontSize = fontSize
        self.regularFont = CTFontCreateWithName("Menlo-Regular" as CFString, fontSize, nil)
        self.boldFont = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
        self.italicFont = CTFontCreateWithName("Menlo-Italic" as CFString, fontSize, nil)
        self.boldItalicFont = CTFontCreateWithName("Menlo-BoldItalic" as CFString, fontSize, nil)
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
        self.grid = grid
        grid.apply(palette: Self.palette(from: theme))
        updateGridSize()
        refresh()
    }

    func update(theme: MicaTheme) {
        guard theme.dark != self.theme.dark ||
                NSColor(theme.surface) != NSColor(self.theme.surface) ||
                NSColor(theme.text) != NSColor(self.theme.text) else { return }
        self.theme = theme
        grid?.apply(palette: Self.palette(from: theme))
        requestDisplay()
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
        refresh()
    }

    func resetContent() {
        grid?.reset()
        hasSelection = false
        selectionAnchor = nil
        pinnedToBottom = true
        accumulatedScrollDelta = 0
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
        regularFont = CTFontCreateWithName("Menlo-Regular" as CFString, fontSize, nil)
        boldFont = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
        italicFont = CTFontCreateWithName("Menlo-Italic" as CFString, fontSize, nil)
        boldItalicFont = CTFontCreateWithName("Menlo-BoldItalic" as CFString, fontSize, nil)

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

    private func updateGridSize() {
        guard let grid else { return }
        let usableWidth = max(0, bounds.width - padding.left - padding.right)
        let usableHeight = max(0, bounds.height - padding.top - padding.bottom)
        guard usableWidth > 0, usableHeight > 0 else { return }
        let cols = UInt16(clamping: max(1, Int(floor(usableWidth / cellSize.width))))
        let rows = UInt16(clamping: max(1, Int(floor(usableHeight / cellSize.height))))
        let scale = window?.backingScaleFactor ?? 2
        grid.resize(
            columns: cols,
            lines: rows,
            cellWidthPx: UInt32(max(1, Int(round(cellSize.width * scale)))),
            cellHeightPx: UInt32(max(1, Int(round(cellSize.height * scale))))
        )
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
            lastFrame = (try? grid.snapshot()) ?? []
            needsSnapshot = false
        }

        // Flip text matrix for upright Core Text drawing in a flipped NSView.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)

        // Pass 1: cell backgrounds and selection fills.
        for (rowIndex, row) in lastFrame.enumerated() {
            let y = padding.top + CGFloat(rowIndex) * cellSize.height
            for (colIndex, cell) in row.enumerated() {
                if cell.isSpacerTail { continue }
                let width = cell.isWide ? cellSize.width * 2 : cellSize.width
                let rect = CGRect(
                    x: padding.left + CGFloat(colIndex) * cellSize.width,
                    y: y,
                    width: width,
                    height: cellSize.height
                )

                var cellBG: CGColor?
                if cell.style.inverse {
                    cellBG = cell.foreground.map(Self.cgColor) ?? fgColor
                } else if let bg = cell.background {
                    cellBG = Self.cgColor(bg)
                }

                if let cellBG {
                    context.setFillColor(cellBG)
                    context.fill(rect)
                }
                if cell.selected {
                    context.setFillColor(selectionColor)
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
                    let font = font(for: cell.style)
                    let attr = NSAttributedString(string: cell.text, attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): cellFG
                    ])
                    let line = CTLineCreateWithAttributedString(attr)
                    context.textPosition = CGPoint(x: x, y: baselineY)
                    CTLineDraw(line, context)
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

        drawScrollbar(in: context)
    }

    private func drawScrollbar(in context: CGContext) {
        guard let scrollbar = grid?.scrollbar(), scrollbar.isScrollable, scrollbar.total > 0 else { return }
        let trackInset: CGFloat = 3
        let thumbWidth: CGFloat = 6
        let trackHeight = max(0, bounds.height - trackInset * 2)
        guard trackHeight > 12 else { return }

        let visibleFraction = CGFloat(scrollbar.len) / CGFloat(scrollbar.total)
        let thumbHeight = max(24, trackHeight * visibleFraction)
        let maxOffset = max(1, scrollbar.total - scrollbar.len)
        let progress = CGFloat(scrollbar.offset) / CGFloat(maxOffset)
        let thumbY = trackInset + (trackHeight - thumbHeight) * progress
        let thumbX = bounds.width - trackInset - thumbWidth

        let rect = CGRect(x: thumbX, y: thumbY, width: thumbWidth, height: thumbHeight)
        let path = CGPath(roundedRect: rect, cornerWidth: thumbWidth / 2, cornerHeight: thumbWidth / 2, transform: nil)
        context.addPath(path)
        context.setFillColor(NSColor(theme.muted.opacity(theme.dark ? 0.55 : 0.45)).cgColor)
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
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let grid else { return }
        let point = gridPoint(for: event)
        if event.clickCount == 3 {
            let maxCol = max(0, Int(grid.columns) - 1)
            grid.setSelection(from: VtGridPoint(column: 0, row: point.row),
                              to: VtGridPoint(column: maxCol, row: point.row))
            hasSelection = true
            selectionAnchor = nil
        } else {
            selectionAnchor = point
            grid.clearSelection()
            hasSelection = false
        }
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grid, let anchor = selectionAnchor else { return }
        let current = gridPoint(for: event)
        grid.setSelection(from: anchor, to: current)
        hasSelection = true
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        selectionAnchor = nil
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
            cursor: rgb(NSColor(theme.accent), fallback: VtRGB(r: 120, g: 160, b: 255))
        )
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
