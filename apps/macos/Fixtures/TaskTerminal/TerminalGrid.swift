import GhosttyVt

/// Single-owner, fixture-only grid. No PTY, host callbacks, or input path.
final class TerminalGrid {
    struct Cell {
        let text: String
        let foreground: GhosttyColorRgb?
        let background: GhosttyColorRgb?
    }

    private var terminal: GhosttyTerminal?
    private var state: GhosttyRenderState?
    private var rows: GhosttyRenderStateRowIterator?
    private var cells: GhosttyRenderStateRowCells?

    init(columns: UInt16, lines: UInt16) throws {
        try check(ghostty_terminal_new(nil, &terminal, columns, lines))
        do {
            var imageBytes: UInt64 = 0
            try check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &imageBytes))
            try check(ghostty_render_state_new(nil, &state))
            try check(ghostty_render_state_row_iterator_new(nil, &rows))
            try check(ghostty_render_state_row_cells_new(nil, &cells))
        } catch {
            release()
            throw error
        }
    }

    deinit { release() }

    private func release() {
        if let cells { ghostty_render_state_row_cells_free(cells) }
        if let rows { ghostty_render_state_row_iterator_free(rows) }
        if let state { ghostty_render_state_free(state) }
        if let terminal { ghostty_terminal_free(terminal) }
        cells = nil
        rows = nil
        state = nil
        terminal = nil
    }

    // This spike feeds only compiled-in bytes, never live logs or files. No
    // independent String decoding: the parser spans arbitrary chunk splits.
    func display(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { ghostty_terminal_vt_write(terminal, $0.baseAddress, $0.count) }
    }

    func scroll(to position: GhosttyTerminalScrollViewportTag) {
        ghostty_terminal_scroll_viewport(terminal, GhosttyTerminalScrollViewport(tag: position, value: .init()))
    }

    func snapshot() throws -> [[Cell]] {
        try check(ghostty_render_state_update(state, terminal))
        try check(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rows))
        var frame: [[Cell]] = []
        while ghostty_render_state_row_iterator_next(rows) {
            try check(ghostty_render_state_row_get(rows, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells))
            var row: [Cell] = []
            while ghostty_render_state_row_cells_next(cells) {
                var count: UInt32 = 0
                try check(ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &count))
                var scalars = [UInt32](repeating: 0, count: Int(count))
                if count > 0 {
                    try scalars.withUnsafeMutableBufferPointer {
                        try check(ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, $0.baseAddress))
                    }
                }
                var foreground = GhosttyColorRgb()
                var background = GhosttyColorRgb()
                let hasForeground = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &foreground) == GHOSTTY_SUCCESS
                let hasBackground = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &background) == GHOSTTY_SUCCESS
                row.append(Cell(text: String(String.UnicodeScalarView(scalars.compactMap(Unicode.Scalar.init))),
                                foreground: hasForeground ? foreground : nil,
                                background: hasBackground ? background : nil))
            }
            frame.append(row)
        }
        return frame
    }
}

private struct VTError: Error { let result: GhosttyResult }

private func check(_ result: GhosttyResult) throws {
    guard result == GHOSTTY_SUCCESS else { throw VTError(result: result) }
}
