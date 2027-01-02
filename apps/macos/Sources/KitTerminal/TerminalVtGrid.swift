import AppKit
import Foundation
import GhosttyVt

/// Mouse event forwarded from `TerminalVtView` to an interactive terminal host.
struct VtMouseEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case press
        case release
        case drag
        case move
        case scrollUp
        case scrollDown
    }

    enum Button: Equatable, Sendable {
        case left
        case middle
        case right
        case none
    }

    let kind: Kind
    let button: Button
    let point: VtGridPoint
    let modifiers: NSEvent.ModifierFlags

    static func == (lhs: VtMouseEvent, rhs: VtMouseEvent) -> Bool {
        lhs.kind == rhs.kind &&
            lhs.button == rhs.button &&
            lhs.point == rhs.point &&
            lhs.modifiers.rawValue == rhs.modifiers.rawValue
    }
}

/// RGB color used by the process-free VT grid.
public struct VtRGB: Equatable, Sendable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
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

/// A visible search match in viewport coordinates.
struct VtSearchMatch: Equatable, Sendable {
    let start: VtGridPoint
    let end: VtGridPoint
    let isSelected: Bool
}

/// Summary of the active terminal search.
public struct VtSearchState: Equatable, Sendable {
    public let total: Int
    public let selectedIndex: Int?

    static let empty = VtSearchState(total: 0, selectedIndex: nil)
}

/// Default palette colors applied to the VT grid.
public struct VtPalette: Equatable, Sendable {
    public let foreground: VtRGB
    public let background: VtRGB
    public let cursor: VtRGB
    /// Optional 16 standard/bright ANSI colors (indices 0...15).
    public let ansi16: [VtRGB]?

    public init(foreground: VtRGB, background: VtRGB, cursor: VtRGB, ansi16: [VtRGB]? = nil) {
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
    /// Callbacks for interactive terminals. Never set for read-only task logs.
    private final class EffectBox {
        var onWritePty: (([UInt8]) -> Void)?
        var onTitleChanged: ((String) -> Void)?
        var onPwdChanged: ((String) -> Void)?
        var onBell: (() -> Void)?
        var colorSchemeDark: Bool = true
    }

    nonisolated(unsafe) private var terminal: GhosttyTerminal?
    nonisolated(unsafe) private var renderState: GhosttyRenderState?
    nonisolated(unsafe) private var rowIterator: GhosttyRenderStateRowIterator?
    nonisolated(unsafe) private var rowCells: GhosttyRenderStateRowCells?
    nonisolated(unsafe) private var searchHandle: GhosttySearch?
    private var effectBox: EffectBox?
    private var activeQuery: String = ""
    private var colorSchemeDark: Bool = true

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
        // Callers own TerminalVtGrid on the main actor; clear callbacks and
        // release handles in reverse borrow order.
        if let terminal {
            _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, nil)
            _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, nil)
            _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_PWD_CHANGED, nil)
            _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_BELL, nil)
            _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, nil)
        }
        if let searchHandle { ghostty_search_free(searchHandle) }
        if let rowCells { ghostty_render_state_row_cells_free(rowCells) }
        if let rowIterator { ghostty_render_state_row_iterator_free(rowIterator) }
        if let renderState { ghostty_render_state_free(renderState) }
        if let terminal { ghostty_terminal_free(terminal) }
    }

    private func release() {
        disableInteractiveEffects()
        if let searchHandle { ghostty_search_free(searchHandle) }
        if let rowCells { ghostty_render_state_row_cells_free(rowCells) }
        if let rowIterator { ghostty_render_state_row_iterator_free(rowIterator) }
        if let renderState { ghostty_render_state_free(renderState) }
        if let terminal { ghostty_terminal_free(terminal) }
        searchHandle = nil
        rowCells = nil
        rowIterator = nil
        renderState = nil
        terminal = nil
    }

    // MARK: - Interactive Effects (opt-in; never used by read-only task logs)

    func enableInteractiveEffects(
        onWritePty: @escaping ([UInt8]) -> Void,
        onTitleChanged: @escaping (String) -> Void,
        onPwdChanged: @escaping (String) -> Void,
        onBell: @escaping () -> Void
    ) {
        guard let terminal else { return }
        let box = EffectBox()
        box.onWritePty = onWritePty
        box.onTitleChanged = onTitleChanged
        box.onPwdChanged = onPwdChanged
        box.onBell = onBell
        box.colorSchemeDark = colorSchemeDark
        effectBox = box

        let userdata = Unmanaged.passUnretained(box).toOpaque()
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, userdata)

        let writePtyFn: GhosttyTerminalWritePtyFn = { _, ud, data, len in
            guard let ud, let data, len > 0 else { return }
            let box = Unmanaged<EffectBox>.fromOpaque(ud).takeUnretainedValue()
            let bytes = Array(UnsafeBufferPointer(start: data, count: len))
            box.onWritePty?(bytes)
        }
        let titleFn: GhosttyTerminalTitleChangedFn = { term, ud in
            guard let term, let ud else { return }
            let box = Unmanaged<EffectBox>.fromOpaque(ud).takeUnretainedValue()
            var str = GhosttyString()
            if ghostty_terminal_get(term, GHOSTTY_TERMINAL_DATA_TITLE, &str) == GHOSTTY_SUCCESS,
               let ptr = str.ptr {
                box.onTitleChanged?(String(decoding: UnsafeBufferPointer(start: ptr, count: str.len), as: UTF8.self))
            }
        }
        let pwdFn: GhosttyTerminalPwdChangedFn = { term, ud in
            guard let term, let ud else { return }
            let box = Unmanaged<EffectBox>.fromOpaque(ud).takeUnretainedValue()
            var str = GhosttyString()
            if ghostty_terminal_get(term, GHOSTTY_TERMINAL_DATA_PWD, &str) == GHOSTTY_SUCCESS,
               let ptr = str.ptr {
                box.onPwdChanged?(String(decoding: UnsafeBufferPointer(start: ptr, count: str.len), as: UTF8.self))
            }
        }
        let bellFn: GhosttyTerminalBellFn = { _, ud in
            guard let ud else { return }
            let box = Unmanaged<EffectBox>.fromOpaque(ud).takeUnretainedValue()
            box.onBell?()
        }
        let colorSchemeFn: GhosttyTerminalColorSchemeFn = { _, ud, outScheme in
            guard let ud, let outScheme else { return false }
            let box = Unmanaged<EffectBox>.fromOpaque(ud).takeUnretainedValue()
            outScheme.pointee = box.colorSchemeDark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
            return true
        }

        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(writePtyFn, to: UnsafeRawPointer.self))
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, unsafeBitCast(titleFn, to: UnsafeRawPointer.self))
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_PWD_CHANGED, unsafeBitCast(pwdFn, to: UnsafeRawPointer.self))
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_BELL, unsafeBitCast(bellFn, to: UnsafeRawPointer.self))
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, unsafeBitCast(colorSchemeFn, to: UnsafeRawPointer.self))
    }

    func disableInteractiveEffects() {
        guard let terminal else { return }
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, nil)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, nil)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_PWD_CHANGED, nil)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_BELL, nil)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, nil)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, nil)
        effectBox = nil
    }

    /// Updates the terminal's reported color scheme for `CSI ? 996 n` queries.
    func setColorScheme(dark: Bool) {
        colorSchemeDark = dark
        effectBox?.colorSchemeDark = dark
    }

    /// Encodes a DEC mode 2031 color scheme report (`ESC [ ? 997 ; 1|2 n`).
    static func encodeColorSchemeReport(dark: Bool) -> [UInt8] {
        let scheme: GhosttyColorScheme = dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
        var buffer = [CChar](repeating: 0, count: 16)
        var written: Int = 0
        let result = buffer.withUnsafeMutableBufferPointer { ptr in
            ghostty_color_scheme_report_encode(scheme, ptr.baseAddress, ptr.count, &written)
        }
        guard result == GHOSTTY_SUCCESS, written > 0 else { return [] }
        return buffer.prefix(written).map { UInt8(bitPattern: $0) }
    }

    /// Queries a DEC private mode (or ANSI mode when `ansi == true`).
    func modeEnabled(_ number: UInt16, ansi: Bool = false) -> Bool {
        guard let terminal else { return false }
        var state = GhosttyTerminalModeConfig(mode: ghostty_mode_new(number, ansi), value: false)
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &state) == GHOSTTY_SUCCESS else {
            return false
        }
        return state.value
    }

    /// Feeds already-filtered display bytes into the VT parser.
    func write(_ bytes: [UInt8]) {
        guard let terminal, !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer {
            ghostty_terminal_vt_write(terminal, $0.baseAddress, $0.count)
        }
        if searchHandle != nil && !activeQuery.isEmpty {
            refreshSearch()
        }
    }

    func reset() {
        guard let terminal else { return }
        ghostty_terminal_reset(terminal)
        if searchHandle != nil && !activeQuery.isEmpty {
            refreshSearch()
        }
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
        if let renderState {
            var dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL
            _ = ghostty_render_state_set(renderState, GHOSTTY_RENDER_STATE_OPTION_DIRTY, &dirty)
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

    // MARK: - Search

    @discardableResult
    func search(for query: String) -> VtSearchState {
        guard let terminal else { return .empty }
        guard !query.isEmpty else {
            clearSearch()
            return .empty
        }
        if searchHandle == nil {
            var created: GhosttySearch?
            guard ghostty_search_new(nil, &created, terminal) == GHOSTTY_SUCCESS, let created else {
                return .empty
            }
            searchHandle = created
        }
        guard let searchHandle else { return .empty }

        let changed = query.caseInsensitiveCompare(activeQuery) != .orderedSame
        activeQuery = query
        query.utf8CString.withUnsafeBufferPointer { buffer in
            // Exclude trailing NUL byte.
            let len = max(0, buffer.count - 1)
            buffer.baseAddress?.withMemoryRebound(to: UInt8.self, capacity: len) { ptr in
                var needle = GhosttyString(ptr: ptr, len: len)
                _ = ghostty_search_set(searchHandle, GHOSTTY_SEARCH_OPT_NEEDLE, &needle)
            }
        }
        _ = ghostty_search_run(searchHandle)
        if changed {
            _ = ghostty_search_set(searchHandle, GHOSTTY_SEARCH_OPT_SELECT_NEXT, nil)
        }
        return currentSearchState()
    }

    @discardableResult
    func searchNext() -> VtSearchState {
        guard let searchHandle, !activeQuery.isEmpty else { return .empty }
        _ = ghostty_search_set(searchHandle, GHOSTTY_SEARCH_OPT_SELECT_NEXT, nil)
        _ = ghostty_search_run(searchHandle)
        return currentSearchState()
    }

    @discardableResult
    func searchPrevious() -> VtSearchState {
        guard let searchHandle, !activeQuery.isEmpty else { return .empty }
        _ = ghostty_search_set(searchHandle, GHOSTTY_SEARCH_OPT_SELECT_PREV, nil)
        _ = ghostty_search_run(searchHandle)
        return currentSearchState()
    }

    func refreshSearch() {
        guard let searchHandle, !activeQuery.isEmpty else { return }
        _ = ghostty_search_run(searchHandle)
    }

    func clearSearch() {
        activeQuery = ""
        guard let searchHandle else { return }
        _ = ghostty_search_set(searchHandle, GHOSTTY_SEARCH_OPT_NEEDLE, nil)
    }

    func currentSearchState() -> VtSearchState {
        guard let searchHandle, !activeQuery.isEmpty else { return .empty }
        var total: Int = 0
        _ = ghostty_search_get(searchHandle, GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, &total)
        var selected: Int = 0
        let hasSelected = ghostty_search_get(searchHandle, GHOSTTY_SEARCH_DATA_SELECTED_INDEX, &selected) == GHOSTTY_SUCCESS
        return VtSearchState(total: total, selectedIndex: hasSelected ? selected : nil)
    }

    func visibleSearchMatches() -> [VtSearchMatch] {
        guard let terminal, let searchHandle, !activeQuery.isEmpty else { return [] }

        var selectedMatch = Self.sizedSelection()
        let hasSelected = ghostty_search_get(searchHandle, GHOSTTY_SEARCH_DATA_SELECTED_MATCH, &selectedMatch) == GHOSTTY_SUCCESS
        let selectedCoords = hasSelected ? viewportBounds(of: selectedMatch, in: terminal) : nil

        var buffer = GhosttySelectionBuffer(ptr: nil, cap: 0, len: 0)
        let sizeResult = ghostty_search_get(searchHandle, GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &buffer)
        guard sizeResult == GHOSTTY_OUT_OF_SPACE || sizeResult == GHOSTTY_SUCCESS, buffer.len > 0 else {
            if let selectedCoords {
                return [VtSearchMatch(start: selectedCoords.start, end: selectedCoords.end, isSelected: true)]
            }
            return []
        }

        var selections = [GhosttySelection](repeating: Self.sizedSelection(), count: buffer.len)
        let got = selections.withUnsafeMutableBufferPointer { ptr -> GhosttyResult in
            var filled = GhosttySelectionBuffer(ptr: ptr.baseAddress, cap: ptr.count, len: 0)
            let result = ghostty_search_get(searchHandle, GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &filled)
            buffer.len = filled.len
            return result
        }
        guard got == GHOSTTY_SUCCESS else { return [] }

        var results: [VtSearchMatch] = []
        results.reserveCapacity(buffer.len)
        for index in 0..<min(buffer.len, selections.count) {
            guard let coords = viewportBounds(of: selections[index], in: terminal) else { continue }
            let isSelected = selectedCoords.map { $0.start == coords.start && $0.end == coords.end } ?? false
            results.append(VtSearchMatch(start: coords.start, end: coords.end, isSelected: isSelected))
        }
        return results
    }

    private func viewportBounds(of selection: GhosttySelection, in terminal: GhosttyTerminal) -> (start: VtGridPoint, end: VtGridPoint)? {
        var startCoord = GhosttyPointCoordinate()
        var endCoord = GhosttyPointCoordinate()
        var startRef = selection.start
        var endRef = selection.end
        guard ghostty_terminal_point_from_grid_ref(terminal, &startRef, GHOSTTY_POINT_TAG_VIEWPORT, &startCoord) == GHOSTTY_SUCCESS,
              ghostty_terminal_point_from_grid_ref(terminal, &endRef, GHOSTTY_POINT_TAG_VIEWPORT, &endCoord) == GHOSTTY_SUCCESS else {
            return nil
        }
        let maxRow = Int(lines)
        let startRow = Int(startCoord.y)
        let endRow = Int(endCoord.y)
        guard startRow >= 0, endRow >= 0, startRow < maxRow, endRow < maxRow else { return nil }
        return (
            VtGridPoint(column: Int(startCoord.x), row: startRow),
            VtGridPoint(column: Int(endCoord.x), row: endRow)
        )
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
