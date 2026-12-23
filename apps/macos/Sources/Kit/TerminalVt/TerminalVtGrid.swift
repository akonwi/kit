import Foundation
import GhosttyVt

/// RGB color used by the process-free VT grid.
struct VtRGB: Equatable, Sendable {
    let r: UInt8
    let g: UInt8
    let b: UInt8

    init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    init(_ color: GhosttyColorRgb) {
        self.init(r: color.r, g: color.g, b: color.b)
    }

    var ghostty: GhosttyColorRgb {
        GhosttyColorRgb(r: r, g: g, b: b)
    }
}

/// Visual attributes for one terminal cell.
struct VtCellStyle: Equatable, Sendable {
    var bold: Bool = false
    var italic: Bool = false
    var faint: Bool = false
    var inverse: Bool = false
    var invisible: Bool = false
    var strikethrough: Bool = false
    var underline: Bool = false

    init(bold: Bool = false, italic: Bool = false, faint: Bool = false, inverse: Bool = false,
         invisible: Bool = false, strikethrough: Bool = false, underline: Bool = false) {
        self.bold = bold
        self.italic = italic
        self.faint = faint
        self.inverse = inverse
        self.invisible = invisible
        self.strikethrough = strikethrough
        self.underline = underline
    }

    init(_ style: GhosttyStyle) {
        bold = style.bold
        italic = style.italic
        faint = style.faint
        inverse = style.inverse
        invisible = style.invisible
        strikethrough = style.strikethrough
        underline = style.underline != GHOSTTY_SGR_UNDERLINE_NONE.rawValue
    }
}

/// Snapshot of one cell in the visible viewport.
struct VtCell: Equatable, Sendable {
    let text: String
    let foreground: VtRGB?
    let background: VtRGB?
    let style: VtCellStyle
    let selected: Bool
    let isWide: Bool
    let isSpacerTail: Bool
}

/// Scrollbar state reported by `libghostty-vt` in row units.
struct VtScrollbar: Equatable, Sendable {
    let total: UInt64
    let offset: UInt64
    let len: UInt64

    static let empty = VtScrollbar(total: 0, offset: 0, len: 0)

    var isScrollable: Bool { total > len }
    var isAtBottom: Bool { offset + len >= total }
}

/// Viewport coordinate (0-based column and row in the visible grid).
struct VtGridPoint: Equatable, Sendable {
    let column: Int
    let row: Int
}

/// Cursor visual style reported by `libghostty-vt`.
enum VtCursorStyle: Equatable, Sendable {
    case bar
    case block
    case underline
    case blockHollow

    init(_ style: GhosttyRenderStateCursorVisualStyle) {
        switch style {
        case GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_BAR: self = .bar
        case GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_UNDERLINE: self = .underline
        case GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_BLOCK_HOLLOW: self = .blockHollow
        default: self = .block
        }
    }
}

/// Cursor state in viewport coordinates.
struct VtCursor: Equatable, Sendable {
    let column: Int
    let row: Int
    let wideTail: Bool
    let style: VtCursorStyle
}

/// Complete viewport snapshot: rows of cells plus optional cursor.
struct VtFrame: Equatable, Sendable {
    let rows: [[VtCell]]
    let cursor: VtCursor?
}

/// Default palette colors applied to the VT grid.
struct VtPalette: Equatable, Sendable {
    let foreground: VtRGB
    let background: VtRGB
    let cursor: VtRGB
    /// Optional 16 standard/bright ANSI colors (indices 0...15).
    let ansi16: [VtRGB]?

    init(foreground: VtRGB, background: VtRGB, cursor: VtRGB, ansi16: [VtRGB]? = nil) {
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.ansi16 = ansi16
    }
}

/// Errors returned by `libghostty-vt`.
struct TerminalVtError: Error, CustomStringConvertible {
    let result: GhosttyResult
    var description: String { "libghostty-vt error \(result.rawValue)" }
}

/// Single-owner, main-actor wrapper around a process-free `libghostty-vt`
/// terminal. No PTY, helper process, host callbacks, clipboard hooks, or input
/// forwarding are registered. Kitty image storage is disabled.
///
/// Structured so both read-only task log tabs and future remote terminal tabs
/// can share the same VT state and renderer.
@MainActor final class TerminalVtGrid {
    nonisolated(unsafe) private var terminal: GhosttyTerminal?
    nonisolated(unsafe) private var renderState: GhosttyRenderState?
    nonisolated(unsafe) private var rowIterator: GhosttyRenderStateRowIterator?
    nonisolated(unsafe) private var rowCells: GhosttyRenderStateRowCells?

    private(set) var columns: UInt16
    private(set) var lines: UInt16

    init(columns: UInt16 = 80, lines: UInt16 = 24, palette: VtPalette? = nil) throws {
        self.columns = max(1, columns)
        self.lines = max(1, lines)
        try Self.check(ghostty_terminal_new(nil, &terminal, self.columns, self.lines))
        do {
            var imageLimit: UInt64 = 0
            try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &imageLimit))
            if let palette { apply(palette: palette) }
            try Self.check(ghostty_render_state_new(nil, &renderState))
            try Self.check(ghostty_render_state_row_iterator_new(nil, &rowIterator))
            try Self.check(ghostty_render_state_row_cells_new(nil, &rowCells))
        } catch {
            release()
            throw error
        }
    }

    deinit {
        // Callers own TerminalVtGrid on the main actor; release handles in
        // reverse borrow order.
        if let rowCells { ghostty_render_state_row_cells_free(rowCells) }
        if let rowIterator { ghostty_render_state_row_iterator_free(rowIterator) }
        if let renderState { ghostty_render_state_free(renderState) }
        if let terminal { ghostty_terminal_free(terminal) }
    }

    private func release() {
        if let rowCells { ghostty_render_state_row_cells_free(rowCells) }
        if let rowIterator { ghostty_render_state_row_iterator_free(rowIterator) }
        if let renderState { ghostty_render_state_free(renderState) }
        if let terminal { ghostty_terminal_free(terminal) }
        rowCells = nil
        rowIterator = nil
        renderState = nil
        terminal = nil
    }

    /// Feeds already-filtered display bytes into the VT parser.
    func write(_ bytes: [UInt8]) {
        guard let terminal, !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer {
            ghostty_terminal_vt_write(terminal, $0.baseAddress, $0.count)
        }
    }

    func reset() {
        guard let terminal else { return }
        ghostty_terminal_reset(terminal)
    }

    func resize(columns: UInt16, lines: UInt16, cellWidthPx: UInt32 = 0, cellHeightPx: UInt32 = 0) {
        let newColumns = max(1, columns)
        let newLines = max(1, lines)
        guard let terminal, newColumns != self.columns || newLines != self.lines else { return }
        self.columns = newColumns
        self.lines = newLines
        _ = ghostty_terminal_resize(terminal, newColumns, newLines, cellWidthPx, cellHeightPx)
    }

    func apply(palette: VtPalette) {
        guard let terminal else { return }
        var fg = palette.foreground.ghostty
        var bg = palette.background.ghostty
        var cursor = palette.cursor.ghostty
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor)

        if let ansi16 = palette.ansi16, ansi16.count == 16 {
            var table = [GhosttyColorRgb](repeating: GhosttyColorRgb(), count: 256)
            let got = table.withUnsafeMutableBufferPointer { buffer -> GhosttyResult in
                ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE, buffer.baseAddress)
            }
            if got == GHOSTTY_SUCCESS {
                for index in 0..<16 {
                    table[index] = ansi16[index].ghostty
                }
                _ = table.withUnsafeMutableBufferPointer { buffer in
                    ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, buffer.baseAddress)
                }
            }
        }
    }

    func scrollbar() -> VtScrollbar {
        guard let terminal else { return .empty }
        var info = GhosttyTerminalScrollbar()
        let result = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &info)
        guard result == GHOSTTY_SUCCESS else { return .empty }
        return VtScrollbar(total: info.total, offset: info.offset, len: info.len)
    }

    func scrollToTop() {
        scroll(GhosttyTerminalScrollViewport(tag: GHOSTTY_SCROLL_VIEWPORT_TOP, value: .init()))
    }

    func scrollToBottom() {
        scroll(GhosttyTerminalScrollViewport(tag: GHOSTTY_SCROLL_VIEWPORT_BOTTOM, value: .init()))
    }

    func scroll(deltaRows: Int) {
        guard deltaRows != 0 else { return }
        var value = GhosttyTerminalScrollViewportValue()
        value.delta = deltaRows
        scroll(GhosttyTerminalScrollViewport(tag: GHOSTTY_SCROLL_VIEWPORT_DELTA, value: value))
    }

    func scroll(toRow row: UInt64) {
        var value = GhosttyTerminalScrollViewportValue()
        value.row = Int(min(row, UInt64(Int.max)))
        scroll(GhosttyTerminalScrollViewport(tag: GHOSTTY_SCROLL_VIEWPORT_ROW, value: value))
    }

    private func scroll(_ viewport: GhosttyTerminalScrollViewport) {
        guard let terminal else { return }
        ghostty_terminal_scroll_viewport(terminal, viewport)
    }

    // MARK: - Selection

    func setSelection(from start: VtGridPoint, to end: VtGridPoint) {
        guard let terminal else { return }
        var startRef = Self.sizedGridRef()
        var endRef = Self.sizedGridRef()
        let maxCol = Int(max(1, columns)) - 1
        let maxRow = Int(max(1, lines)) - 1

        let sPoint = GhosttyPoint(
            tag: GHOSTTY_POINT_TAG_VIEWPORT,
            value: .init(coordinate: GhosttyPointCoordinate(
                x: UInt16(clamping: min(max(0, start.column), maxCol)),
                y: UInt32(clamping: min(max(0, start.row), maxRow))
            ))
        )
        let ePoint = GhosttyPoint(
            tag: GHOSTTY_POINT_TAG_VIEWPORT,
            value: .init(coordinate: GhosttyPointCoordinate(
                x: UInt16(clamping: min(max(0, end.column), maxCol)),
                y: UInt32(clamping: min(max(0, end.row), maxRow))
            ))
        )
        guard ghostty_terminal_grid_ref(terminal, sPoint, &startRef) == GHOSTTY_SUCCESS,
              ghostty_terminal_grid_ref(terminal, ePoint, &endRef) == GHOSTTY_SUCCESS else {
            return
        }
        var selection = Self.sizedSelection()
        selection.start = startRef
        selection.end = endRef
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection)
    }

    func selectWord(at point: VtGridPoint) {
        guard let terminal else { return }
        var ref = Self.sizedGridRef()
        let maxCol = Int(max(1, columns)) - 1
        let maxRow = Int(max(1, lines)) - 1
        let target = GhosttyPoint(
            tag: GHOSTTY_POINT_TAG_VIEWPORT,
            value: .init(coordinate: GhosttyPointCoordinate(
                x: UInt16(clamping: min(max(0, point.column), maxCol)),
                y: UInt32(clamping: min(max(0, point.row), maxRow))
            ))
        )
        guard ghostty_terminal_grid_ref(terminal, target, &ref) == GHOSTTY_SUCCESS else { return }
        var options = GhosttyTerminalSelectWordOptions()
        options.size = MemoryLayout<GhosttyTerminalSelectWordOptions>.size
        options.ref = ref
        options.boundary_codepoints = nil
        options.boundary_codepoints_len = 0
        var selection = Self.sizedSelection()
        guard ghostty_terminal_select_word(terminal, &options, &selection) == GHOSTTY_SUCCESS else { return }
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection)
    }

    func selectAll() {
        guard let terminal else { return }
        var selection = Self.sizedSelection()
        guard ghostty_terminal_select_all(terminal, &selection) == GHOSTTY_SUCCESS else { return }
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection)
    }

    func clearSelection() {
        guard let terminal else { return }
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, nil)
    }

    func selectedText() -> String? {
        guard let terminal else { return nil }
        var options = GhosttyTerminalSelectionFormatOptions()
        options.size = MemoryLayout<GhosttyTerminalSelectionFormatOptions>.size
        options.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN
        options.unwrap = true
        options.trim = true
        options.selection = nil

        var ptr: UnsafeMutablePointer<UInt8>?
        var len: Int = 0
        let result = ghostty_terminal_selection_format_alloc(terminal, nil, options, &ptr, &len)
        guard result == GHOSTTY_SUCCESS, let ptr else { return nil }
        defer { ghostty_free(nil, ptr, len) }
        guard len > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    // MARK: - Snapshot

    func snapshot() throws -> [[VtCell]] {
        try frameSnapshot().rows
    }

    func frameSnapshot() throws -> VtFrame {
        guard let terminal, let renderState else { return VtFrame(rows: [], cursor: nil) }
        try Self.check(ghostty_render_state_update(renderState, terminal))

        var cursorInfo = GhosttyRenderStateCursor()
        cursorInfo.size = MemoryLayout<GhosttyRenderStateCursor>.size
        var cursor: VtCursor?
        if ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursorInfo) == GHOSTTY_SUCCESS,
           cursorInfo.visible, cursorInfo.viewport_has_value {
            cursor = VtCursor(
                column: Int(cursorInfo.viewport_x),
                row: Int(cursorInfo.viewport_y),
                wideTail: cursorInfo.wide_tail,
                style: VtCursorStyle(cursorInfo.visual_style)
            )
        }

        try Self.check(ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rowIterator))
        var frame: [[VtCell]] = []
        frame.reserveCapacity(Int(lines))

        while ghostty_render_state_row_iterator_next(rowIterator) {
            try Self.check(ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &rowCells))
            var row: [VtCell] = []
            row.reserveCapacity(Int(columns))

            while ghostty_render_state_row_cells_next(rowCells) {
                var rawCell: GhosttyCell = 0
                var wide: GhosttyCellWide = GHOSTTY_CELL_WIDE_NARROW
                if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &rawCell) == GHOSTTY_SUCCESS {
                    _ = ghostty_cell_get(rawCell, GHOSTTY_CELL_DATA_WIDE, &wide)
                }

                var count: UInt32 = 0
                try Self.check(ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &count))
                let text: String
                if count > 0 {
                    var scalars = [UInt32](repeating: 0, count: Int(count))
                    try scalars.withUnsafeMutableBufferPointer {
                        try Self.check(ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, $0.baseAddress))
                    }
                    text = String(String.UnicodeScalarView(scalars.compactMap(Unicode.Scalar.init)))
                } else {
                    text = ""
                }

                var hasStyling = false
                _ = ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &hasStyling)
                let style: VtCellStyle
                if hasStyling {
                    var ghosttyStyle = GhosttyStyle()
                    ghosttyStyle.size = MemoryLayout<GhosttyStyle>.size
                    if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &ghosttyStyle) == GHOSTTY_SUCCESS {
                        style = VtCellStyle(ghosttyStyle)
                    } else {
                        style = VtCellStyle()
                    }
                } else {
                    style = VtCellStyle()
                }

                var fg = GhosttyColorRgb()
                var bg = GhosttyColorRgb()
                let hasFG = ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg) == GHOSTTY_SUCCESS
                let hasBG = ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg) == GHOSTTY_SUCCESS

                var selected = false
                _ = ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_SELECTED, &selected)

                row.append(VtCell(
                    text: text,
                    foreground: hasFG ? VtRGB(fg) : nil,
                    background: hasBG ? VtRGB(bg) : nil,
                    style: style,
                    selected: selected,
                    isWide: wide == GHOSTTY_CELL_WIDE_WIDE,
                    isSpacerTail: wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD
                ))
            }
            frame.append(row)
        }
        return VtFrame(rows: frame, cursor: cursor)
    }

    private static func sizedGridRef() -> GhosttyGridRef {
        var ref = GhosttyGridRef()
        ref.size = MemoryLayout<GhosttyGridRef>.size
        return ref
    }

    private static func sizedSelection() -> GhosttySelection {
        var sel = GhosttySelection()
        sel.size = MemoryLayout<GhosttySelection>.size
        return sel
    }

    private static func check(_ result: GhosttyResult) throws {
        guard result == GHOSTTY_SUCCESS else { throw TerminalVtError(result: result) }
    }
}
