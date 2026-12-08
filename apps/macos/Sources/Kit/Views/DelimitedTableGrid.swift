import AppKit
import KitClient
import SwiftUI

/// What Find has for a table, as plain values, so the grid updates when any changes.
struct DelimitedTableFindState: Equatable {
    var open = false
    var searches = 0
    var reveal = 0
    var dismiss = 0
    var current: Int?
}

/// Lines to bring into view: a followed link's or a revealed comment's.
struct DelimitedTableReveal: Equatable {
    let id: UUID
    let lines: ClosedRange<Int>
}

/// A CSV or TSV file as a grid over `DelimitedTableModel`: a pinned header
/// and row numbers, rows and columns built only as they scroll into view,
/// fixed row heights, and column widths from a sample, so a file of any size
/// the model takes scrolls at once. Cells select like a spreadsheet's.
struct DelimitedTableGrid: NSViewRepresentable {
    let model: DelimitedTableModel
    let version: Int
    let tableID: Int
    let theme: MicaTheme
    let find: FileFind?
    let findState: DelimitedTableFindState
    let reveal: DelimitedTableReveal?
    let revealed: (UUID) -> Void
    /// 1-based source lines that have comments.
    let notes: [ClosedRange<Int>]
    /// Begins a comment on 1-based source lines; nil when the file takes none.
    let comment: ((ClosedRange<Int>) -> Void)?
    /// The display positions of the selected rows, or nil.
    let selectionChanged: (IndexSet?) -> Void

    func makeCoordinator() -> DelimitedTableGridController { DelimitedTableGridController() }
    func makeNSView(context: Context) -> NSView { context.coordinator.container }
    func updateNSView(_ view: NSView, context: Context) { context.coordinator.update(self) }
    static func dismantleNSView(_ view: NSView, coordinator: DelimitedTableGridController) { coordinator.stop() }
}

/// The grid's colors, from the theme.
struct DelimitedTableColors: Equatable {
    var surface: NSColor, header: NSColor, selection: NSColor, text: NSColor, muted: NSColor
    var border: NSColor, accent: NSColor, match: NSColor, current: NSColor

    @MainActor init(_ theme: MicaTheme) {
        surface = NSColor(theme.surface); header = NSColor(theme.raised); selection = NSColor(theme.hover)
        text = NSColor(theme.text); muted = NSColor(theme.muted); border = NSColor(theme.border); accent = NSColor(theme.accent)
        (match, current) = FileFindPainter.colors(theme)
    }
}

@MainActor final class DelimitedTableGridController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    typealias Selection = DelimitedTableSelection
    static let rowHeight: CGFloat = 26
    static let headerHeight: CGFloat = 30
    static let minimumWidth: CGFloat = 56
    static let sampledWidth: CGFloat = 320
    static let fittedWidth: CGFloat = 640
    /// What a cell draws of a long value; the rest is a copy away.
    static let shownUnits = 512
    /// The most rows a comment takes, as the editor's selection does.
    static let commentRows = 200

    let container = NSView()
    let scroll = NSScrollView()
    let table = DelimitedTableView()
    let rowNumbers: DelimitedTableRowNumbers
    let frozenColumns: DelimitedTableFrozenColumns

    private var input: DelimitedTableGrid?
    private var colors: DelimitedTableColors?
    private var shownTableID = -1
    private var shownVersion = -1
    private var shownFind = DelimitedTableFindState()
    private var shownReveal: UUID?
    private var shownPieces = -1
    private var shownNotes: [ClosedRange<Int>] = []
    private var stopped = false
    /// Set inside `update`, when SwiftUI state can't change.
    private var updating = false
    /// Set while the table's own row selection is brought in line, for accessibility.
    private var mirroring = false
    private var observers: [NSObjectProtocol] = []
    private var copying: Task<Void, Never>?

    private(set) var selection: Selection?
    /// The active cell's record and column, which keep the selection across a sort.
    private var activeRecord: (row: Int, column: Int)?
    private var marks: [Int: [Range<Int>]] = [:]
    private var currentMatch: FindMatch?
    private var noteRows: Set<Int> = []
    private let cellFont = Typography.shared.font(size: 12, mono: true)
    private let headerFont = Typography.shared.font(size: 12, weight: .semibold)
    private var characterWidth: CGFloat { ("0" as NSString).size(withAttributes: [.font: cellFont]).width }

    private var model: DelimitedTableModel? { input?.model }
    private var headerView: DelimitedTableHeaderView? { table.headerView as? DelimitedTableHeaderView }
    private var data: DelimitedTable? { input?.model.table }
    private var size: Selection.Size { .init(rows: table.numberOfRows, columns: table.numberOfColumns) }

    override init() {
        rowNumbers = DelimitedTableRowNumbers(scrollView: scroll, table: table)
        frozenColumns = DelimitedTableFrozenColumns(scrollView: scroll, table: table)
        super.init()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = .init()
        scroll.drawsBackground = true
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        table.style = .plain
        table.rowHeight = Self.rowHeight
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        // The grid draws its own selection; the table's row selection only
        // mirrors it for accessibility.
        table.selectionHighlightStyle = .none
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsColumnSelection = false
        table.allowsTypeSelect = false
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.focusRingType = .none
        table.headerView = DelimitedTableHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: Self.headerHeight))
        table.cornerView = nil
        table.delegate = self
        table.dataSource = self
        table.menu = NSMenu()
        table.menu?.delegate = self
        table.grid = self
        scroll.documentView = table
        rowNumbers.grid = self
        frozenColumns.grid = self
        placeFrozenColumns()
        headerView?.fit = { [weak self] in self?.fit($0) }
        headerView?.columnMenu = { [weak self] in self?.columnMenu($0) }

        // Row numbers sit beside the scroll view, pinned as the grid scrolls
        // sideways, and draw from the table's own geometry as it scrolls down.
        container.clipsToBounds = true
        container.addSubview(rowNumbers)
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            rowNumbers.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rowNumbers.topAnchor.constraint(equalTo: container.topAnchor),
            rowNumbers.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            rowNumbers.width,
            scroll.leadingAnchor.constraint(equalTo: rowNumbers.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: scroll.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.rowNumbers.needsDisplay = true
                    self?.updateFrozenColumns()
                }
            })
        }
    }

    // MARK: Frozen columns

    /// How many columns, from the first, the person chose to keep in view.
    var frozenCount: Int {
        let count = model?.frozenColumns ?? 0
        return count < table.numberOfColumns ? count : 0
    }

    /// The frozen columns' width as they stay in view while the grid scrolls
    /// sideways, or 0 when none are, or when they'd leave too little room
    /// for the rest to scroll through.
    var frozenWidth: CGFloat {
        let count = frozenCount
        guard count > 0 else { return 0 }
        let width = table.rect(ofColumn: count - 1).maxX
        return width <= scroll.contentView.bounds.width - Self.sampledWidth / 2 ? width : 0
    }

    /// Shows the frozen columns over the scrolled grid's left edge, or hides
    /// them while the table's own are where they'd be.
    func updateFrozenColumns() {
        let width = frozenWidth
        let scrolled = scroll.contentView.bounds.minX > 0
        frozenColumns.isHidden = width == 0 || !scrolled
        guard !frozenColumns.isHidden else { return }
        let frame = NSRect(x: 0, y: 0, width: width, height: scroll.bounds.height)
        if frozenColumns.frame != frame { frozenColumns.frame = frame }
        frozenColumns.needsDisplay = true
    }

    /// Keeps the frozen columns under the scrollers, which replace themselves for a theme.
    private func placeFrozenColumns() {
        scroll.addSubview(frozenColumns, positioned: .below, relativeTo: scroll.horizontalScroller)
    }

    func stop() {
        stopped = true
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        copying?.cancel()
        if let find = input?.find, find.corpus == .rendered {
            find.visibleAnchor = { .start }
            find.selectedText = { nil }
        }
    }

    // MARK: Updates

    func update(_ input: DelimitedTableGrid) {
        guard !stopped else { return }
        updating = true
        defer { updating = false }
        self.input = input
        let colors = DelimitedTableColors(input.theme)
        if colors != self.colors {
            self.colors = colors
            scroll.backgroundColor = colors.surface
            table.backgroundColor = colors.surface
            headerView?.colors = colors
            rowNumbers.colors = colors
            frozenColumns.colors = colors
            scroll.useKitScrollers(input.theme)
            placeFrozenColumns()
            table.reloadData()
        }
        if input.tableID != shownTableID {
            shownTableID = input.tableID
            shownVersion = input.version
            clearMarks()
            rebuildColumns()
            // A changed file's row numbers name other records.
            reloadRows(keepingSelection: false)
        } else if input.version != shownVersion {
            shownVersion = input.version
            clearMarks()
            updateSortIndicators()
            reloadRows(keepingSelection: true)
        }
        if input.notes != shownNotes {
            shownNotes = input.notes
            noteRows = Set(input.notes.flatMap { lines in
                (data?.records(intersecting: lines) ?? 0..<0).compactMap { $0 > 0 ? $0 - 1 : nil }
            })
            rowNumbers.needsDisplay = true
        }
        connectFind(input)
        updateFrozenColumns()
        if let reveal = input.reveal, reveal.id != shownReveal, data != nil {
            shownReveal = reveal.id
            show(lines: reveal.lines)
            input.revealed(reveal.id)
        }
    }

    private func rebuildColumns() {
        for column in table.tableColumns.reversed() { table.removeTableColumn(column) }
        guard let data else { headerView?.columns = []; return }
        let hints = model?.hints ?? []
        var headers: [DelimitedTableHeaderView.Column] = []
        for index in 0..<data.columnCount {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
            // A plain cell: AppKit copies cells bitwise, which Swift-stored state doesn't survive.
            let cell = NSTableHeaderCell(textCell: data.header.map { Self.oneLine(data.cell(index, in: $0)) } ?? "")
            headers.append(.init(title: cell.stringValue, alignsRight: hints.indices.contains(index) && hints[index].numeric))
            column.headerCell = cell
            column.resizingMask = .userResizingMask
            column.minWidth = Self.minimumWidth
            column.maxWidth = 4_000
            let characters = CGFloat(hints.indices.contains(index) ? hints[index].characters : 8)
            let title = (cell.stringValue as NSString).size(withAttributes: [.font: headerFont]).width + 36
            column.width = min(Self.sampledWidth, max(Self.minimumWidth, characters * characterWidth + 20, title))
            table.addTableColumn(column)
        }
        headerView?.columns = headers
        rowNumbers.thickness = rowNumbers.thickness(digits: String(max(1, data.rowCount)).count)
        updateSortIndicators()
        updateFrozenColumns()
    }

    /// Reloads after the order changes; the selection follows its active
    /// cell's record, or clears for a new table.
    private func reloadRows(keepingSelection: Bool) {
        if !keepingSelection { activeRecord = nil }
        let kept = activeRecord.flatMap { record in
            model?.position(of: record.row).map { Selection(.init(position: $0, column: record.column)) }
        }
        table.reloadData()
        select(kept, reveal: false)
    }

    /// Drops highlights that name pieces of an index being replaced; the
    /// search that follows the new pieces paints again.
    private func clearMarks() {
        marks = [:]
        currentMatch = nil
        headerView?.clearMarks()
    }

    private func updateSortIndicators() {
        headerView?.sort = model?.sort.map { ($0.column, $0.direction == .ascending ? "↑" : "↓") }
        frozenColumns.needsDisplay = true
    }

    // MARK: Selection

    /// Makes `selection` what's selected and draws it; `reveal` scrolls its
    /// active cell into view.
    func select(_ selection: Selection?, reveal: Bool, center: Bool = false) {
        let selection = selection.flatMap { size.rows > 0 && size.columns > 0 ? $0.clamped(to: size) : nil }
        let rowsBefore = self.selection?.rowSet
        self.selection = selection
        activeRecord = selection.flatMap { selection in
            model?.row(at: selection.active.position).map { ($0, selection.active.column) }
        }
        table.enumerateAvailableRowViews { view, position in
            (view as? DelimitedTableRowView)?.selection = slice(position)
        }
        rowNumbers.needsDisplay = true
        frozenColumns.needsDisplay = true
        mirroring = true
        table.selectRowIndexes(selection?.rowSet ?? IndexSet(), byExtendingSelection: false)
        mirroring = false
        if reveal, let active = selection?.active { show(active, center: center) }
        if selection?.rowSet != rowsBefore {
            let rows = selection?.rowSet
            // SwiftUI state can't change during its view update.
            if updating { Task { @MainActor [weak self] in self?.input?.selectionChanged(rows) } }
            else { input?.selectionChanged(rows) }
        }
    }

    /// How the selection crosses the row at `position`.
    func slice(_ position: Int) -> DelimitedTableRowView.Slice? {
        guard let selection, selection.containsRow(position) else { return nil }
        // Neighbouring selected rows share an outline; each run gets its own.
        return .init(columns: selection.columns, top: !selection.containsRow(position - 1),
                     bottom: !selection.containsRow(position + 1), filled: !selection.isSingleCell)
    }

    private func show(_ cell: Selection.Cell, center: Bool) {
        scrollColumnIntoView(cell.column)
        guard cell.position >= 0, cell.position < table.numberOfRows else { return }
        guard center else { table.scrollRowToVisible(cell.position); return }
        let rect = table.rect(ofRow: cell.position)
        let clip = scroll.contentView
        let y = min(max(0, rect.midY - clip.bounds.height / 2), max(0, table.frame.height - clip.bounds.height))
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    /// Scrolls sideways so `column` shows clear of the frozen columns,
    /// which are always in view themselves.
    private func scrollColumnIntoView(_ column: Int) {
        guard column < table.numberOfColumns else { return }
        let frozen = frozenWidth
        guard column >= frozenCount || frozen == 0 else { return }
        let clip = scroll.contentView, rect = table.rect(ofColumn: column)
        var x = clip.bounds.minX
        if rect.minX < x + frozen { x = rect.minX - frozen }
        else if rect.maxX > x + clip.bounds.width { x = min(rect.minX - frozen, rect.maxX - clip.bounds.width) }
        else { return }
        let bounds = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: x, y: clip.bounds.minY), size: clip.bounds.size))
        clip.scroll(to: bounds.origin)
        scroll.reflectScrolledClipView(clip)
    }

    /// The cell under a point in the table, clamped to the table's edges so
    /// a drag past them keeps extending to the last row or column. Where
    /// the frozen columns show, it's theirs.
    func cell(at point: NSPoint) -> Selection.Cell? {
        guard size.rows > 0, size.columns > 0 else { return nil }
        let y = min(max(point.y, 0), table.bounds.maxY - 1)
        let x = min(max(point.x, 0), table.rect(ofColumn: size.columns - 1).maxX - 1)
        let frozen = frozenColumns.isHidden ? 0 : frozenColumns.frame.width
        let underFrozen = frozen > 0 && x < scroll.contentView.bounds.minX + frozen
        let position = table.row(at: NSPoint(x: x, y: y))
        // The frozen columns show where they'd be unscrolled.
        let column = table.column(at: NSPoint(x: underFrozen ? x - scroll.contentView.bounds.minX : x, y: y))
        guard position >= 0, column >= 0 else { return nil }
        return .init(position: position, column: column)
    }

    /// A press in a cell: selects it, or with ⇧ extends to it.
    func pressCell(_ cell: Selection.Cell, extending: Bool) {
        let next = extending ? selection.map { Selection(anchor: $0.anchor, active: cell) } ?? Selection(cell) : Selection(cell)
        select(next, reveal: false)
    }

    /// A drag from a cell press reaching `cell`.
    func dragCell(to cell: Selection.Cell) {
        guard let selection, selection.active != cell else { return }
        select(Selection(anchor: selection.anchor, active: cell), reveal: false)
    }

    /// A press on a row number: selects the row, with ⇧ extends to it, or
    /// with ⌘ adds it to the rows selected or takes it away.
    func pressRow(_ position: Int, extending: Bool, toggling: Bool = false) {
        if toggling {
            select(selection.map { $0.togglingRow(position, in: size) } ?? .rows(position, position, in: size), reveal: false)
        } else if extending, let selection {
            select(selection.extendingRows(to: position, in: size), reveal: false)
        } else {
            select(.rows(position, position, in: size), reveal: false)
        }
    }

    /// A drag from a row-number press reaching `position`.
    func dragRow(to position: Int) {
        guard let selection, selection.active.position != position else { return }
        select(selection.extendingRows(to: position, in: size), reveal: false)
    }

    /// Before a context menu: a click outside the selection selects what was clicked.
    func prepareMenu(cell: Selection.Cell?, row: Int?) {
        if let cell, selection?.contains(cell) != true { select(Selection(cell), reveal: false) }
        if let row, selection.map({ $0.containsRow(row) && $0.isWholeRows(in: size) }) != true {
            select(.rows(row, row, in: size), reveal: false)
        }
    }

    /// Scrolls toward a point past the visible rows while a drag selects.
    func autoscroll(toward point: NSPoint, horizontally: Bool) {
        let visible = table.visibleRect
        let target = NSRect(x: horizontally ? point.x : visible.midX, y: point.y, width: 1, height: 1)
        guard !visible.contains(target.origin) else { return }
        table.scrollToVisible(target)
    }

    /// A key on the grid; false for one it doesn't take.
    func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let shift = flags.contains(.shift), command = flags.contains(.command)
        let page = max(1, table.rows(in: table.visibleRect).length - 1)
        func move(_ rows: Int, _ columns: Int, extending: Bool = shift) -> Bool {
            let start = selection ?? Selection(.init(position: 0, column: 0))
            select(selection == nil ? start.clamped(to: size) : start.moved(rows: rows, columns: columns, extending: extending, in: size),
                   reveal: true)
            return true
        }
        let far = max(size.rows, size.columns)
        switch event.keyCode {
        case 123: return move(0, command ? -far : -1)
        case 124: return move(0, command ? far : 1)
        case 125: return move(command ? far : 1, 0)
        case 126: return move(command ? -far : -1, 0)
        case 115: return move(-far, 0)
        case 119: return move(far, 0)
        case 116: return move(-page, 0)
        case 121: return move(page, 0)
        case 48: return move(0, shift ? -1 : 1, extending: false)
        case 36, 76: return move(shift ? -1 : 1, 0, extending: false)
        case 53:
            guard let selection, !selection.isSingleCell else { return false }
            select(Selection(selection.active), reveal: true)
            return true
        case 49 where shift || flags.contains(.control):
            guard let selection else { return false }
            select(shift ? selection.wholeRows(in: size) : selection.wholeColumns(in: size), reveal: false)
            return true
        default:
            return false
        }
    }

    func selectAll() { select(.all(size), reveal: false) }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // Only an assistive app changes the mirrored row selection itself.
        guard !mirroring else { return }
        let rows = table.selectedRowIndexes
        select(rows.last.flatMap { .rows(rows, active: $0, in: size) }, reveal: false)
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        table.enumerateAvailableRowViews { view, _ in view.needsDisplay = true }
        updateFrozenColumns()
    }

    // MARK: Find

    private func connectFind(_ input: DelimitedTableGrid) {
        guard let find = input.find, let index = model?.findIndex else { return }
        if shownPieces != input.version {
            shownPieces = input.version
            find.setPieces(index.pieces, corpus: .rendered)
        }
        find.visibleAnchor = { [weak self] in
            guard let self, let index = self.model?.findIndex else { return .start }
            let top = self.table.rows(in: self.table.visibleRect).location
            guard top > 0, top != NSNotFound, index.starts.indices.contains(top + 1) else { return .start }
            return FindPosition(piece: index.starts[top + 1], offset: 0)
        }
        find.selectedText = { [weak self] in
            guard let self, let selection = self.selection, selection.isSingleCell,
                  let index = self.model?.findIndex,
                  let piece = index.piece(position: selection.active.position, column: selection.active.column),
                  !index.pieces[piece].isEmpty else { return nil }
            return (index.pieces[piece], FindPosition(piece: piece, offset: 0))
        }
        let state = input.findState
        guard state != shownFind else { return }
        let previous = shownFind
        shownFind = state
        if state.searches != previous.searches || state.open != previous.open || state.current != previous.current {
            var marks: [Int: [Range<Int>]] = [:]
            if state.open, find.corpus == .rendered {
                for match in find.matches { marks[match.piece, default: []].append(match.range) }
            }
            self.marks = marks
            currentMatch = state.open ? find.currentMatch : nil
            headerView?.marks = Dictionary(uniqueKeysWithValues: (0..<table.numberOfColumns).compactMap { column in
                index.piece(position: -1, column: column).map { piece in
                    (column, (all: marks[piece] ?? [], current: currentMatch.flatMap { $0.piece == piece ? $0.range : nil }))
                }
            })
            reloadVisibleCells()
        }
        if state.reveal != previous.reveal, let match = find.currentMatch, find.corpus == .rendered,
           let cell = index.cell(of: match.piece) {
            if cell.position >= 0 {
                select(Selection(.init(position: cell.position, column: cell.column)), reveal: true, center: true)
            } else {
                scrollColumnIntoView(cell.column)
            }
        }
        if state.dismiss != previous.dismiss, find.corpus == .rendered {
            table.window?.makeFirstResponder(table)
        }
    }

    private func reloadVisibleCells() {
        let rows = table.rows(in: table.visibleRect)
        let columns = table.columnIndexes(in: table.visibleRect)
        frozenColumns.needsDisplay = true
        guard rows.length > 0, !columns.isEmpty else { return }
        table.reloadData(forRowIndexes: IndexSet(integersIn: rows.location..<NSMaxRange(rows)), columnIndexes: columns)
    }

    // MARK: Data source

    func numberOfRows(in tableView: NSTableView) -> Int { model?.order.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row position: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier, let column = Int(identifier.rawValue),
              let text = text(position: position, column: column) else { return nil }
        let cell = (tableView.makeView(withIdentifier: DelimitedTableCell.identifier, owner: nil) as? DelimitedTableCell)
            ?? DelimitedTableCell()
        cell.configure(text)
        return cell
    }

    /// A cell's value as it shows: one line, aligned for its column, with Find's matches.
    func text(position: Int, column: Int) -> NSAttributedString? {
        guard let data, let colors, let row = model?.row(at: position) else { return nil }
        let piece = model?.findIndex?.piece(position: position, column: column)
        let current = currentMatch.flatMap { match in match.piece == piece ? match.range : nil }
        return DelimitedTableCell.text(data.cell(column, in: data.record(row)), font: cellFont, colors: colors,
                                       alignsRight: model?.hints.indices.contains(column) == true && model?.hints[column].numeric == true,
                                       marks: piece.flatMap { marks[$0] } ?? [], current: current)
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = DelimitedTableRowView()
        view.colors = colors
        view.selection = slice(row)
        return view
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard let column = Int(tableColumn.identifier.rawValue) else { return }
        sort(column)
    }

    /// A click on a column's title: sorts by it, or turns the sort around or off.
    func sort(_ column: Int) { model?.cycleSort(column) }

    func tableView(_ tableView: NSTableView, shouldReorderColumn columnIndex: Int, toColumn newColumnIndex: Int) -> Bool { false }

    // MARK: Row numbers

    /// The number of the record at a display position: its place among
    /// the file's rows, from 1, which it keeps when sorted.
    func number(at position: Int) -> Int? { model?.row(at: position).map { $0 + 1 } }

    func hasNotes(at position: Int) -> Bool { model?.row(at: position).map(noteRows.contains) ?? false }

    // MARK: Copying and comments

    /// Selects and centres the records `lines` touch that sit together at the
    /// first of them, across every column.
    private func show(lines: ClosedRange<Int>) {
        guard let first = model?.positions(showing: lines).first else { return }
        select(.rows(first, first, in: size), reveal: true, center: true)
        table.window?.makeFirstResponder(table)
    }

    /// ⌘C: the selection, as TSV.
    func copySelection() {
        guard let selection else { return }
        copy(rows: selection.rowSet, columns: selection.columns)
    }

    private func copy(rows: IndexSet, columns: ClosedRange<Int>) {
        guard let data, let model else { return }
        // The order is shared, not copied; the worker looks the rows up in it.
        let order = model.order
        copying?.cancel()
        copying = Task {
            guard let text = try? await data.copyBlock(order: order, positions: rows, columns: columns),
                  !Task.isCancelled else { return }
            Self.copy(text)
        }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The source lines of the selected rows when they're whole lines in
    /// a row, few enough for a comment.
    private var commentLines: ClosedRange<Int>? {
        guard let selection, selection.rowSet.count <= Self.commentRows, let data, let model else { return nil }
        let rows = selection.rowSet.compactMap(model.row(at:)).sorted()
        guard let first = rows.first, let last = rows.last, last - first == rows.count - 1 else { return nil }
        return data.record(first).lines.lowerBound...data.record(last).lines.upperBound
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let selection, data != nil else { return }
        menu.addItem(MenuAction.item("Copy") { [weak self] in self?.copySelection() })
        if !selection.isWholeRows(in: size) {
            let rows = selection.rowSet, columns = 0...max(0, size.columns - 1)
            menu.addItem(MenuAction.item(rows.count == 1 ? "Copy Row" : "Copy Rows") { [weak self] in
                self?.copy(rows: rows, columns: columns)
            })
        }
        if let comment = input?.comment, let lines = commentLines {
            menu.addItem(.separator())
            menu.addItem(MenuAction.item(selection.rowSet.count == 1 ? "Comment on Row" : "Comment on Rows") { comment(lines) })
        }
    }

    /// A column title's menu: freeze the columns up to it, or unfreeze them.
    func columnMenu(_ column: Int) -> NSMenu? {
        guard let model, column < table.numberOfColumns else { return nil }
        let menu = NSMenu()
        let frozen = model.frozenColumns
        if column < table.numberOfColumns - 1, frozen != column + 1 {
            let names = headerView?.columns ?? []
            let name = names.indices.contains(column) ? names[column].title : ""
            let title = column == 0 ? "Freeze First Column"
                : "Freeze Columns Through " + (name.isEmpty ? "Column \(column + 1)" : String(name.prefix(40)))
            menu.addItem(MenuAction.item(title) { [weak self] in self?.freeze(column + 1) })
        }
        if frozen > 0 {
            menu.addItem(MenuAction.item(frozen == 1 ? "Unfreeze Column" : "Unfreeze Columns") { [weak self] in self?.freeze(0) })
        }
        return menu.items.isEmpty ? nil : menu
    }

    /// Keeps the first `count` columns in view, or none.
    func freeze(_ count: Int) {
        model?.freezeColumns(count)
        updateFrozenColumns()
    }

    /// Fits a column to the widest of its title and the values that show.
    func fit(_ column: Int) {
        guard let data, column < table.numberOfColumns, let model else { return }
        let rows = table.rows(in: table.visibleRect)
        var width = (table.tableColumns[column].headerCell.stringValue as NSString).size(withAttributes: [.font: headerFont]).width + 36
        for position in rows.location..<NSMaxRange(rows) {
            guard let row = model.row(at: position) else { continue }
            let text = Self.oneLine(data.cell(column, in: data.record(row)))
            width = max(width, (text as NSString).size(withAttributes: [.font: cellFont]).width + 20)
        }
        table.tableColumns[column].width = min(Self.fittedWidth, max(Self.minimumWidth, ceil(width)))
    }

    /// A value as one line of at most `shownUnits` UTF-16 units: each line
    /// break becomes one ↵ and a tab a space, so find ranges still line up.
    static func oneLine(_ value: String) -> String {
        // One unit past the limit says whether there's more, without counting the rest.
        var units = Array(value.utf16.prefix(shownUnits + 1))
        let cut = units.count > shownUnits
        if cut { units.removeLast() }
        guard cut || units.contains(where: { $0 == 9 || $0 == 10 || $0 == 13 }) else { return value }
        var out = units
        for index in out.indices {
            switch out[index] {
            case 13: out[index] = index + 1 < out.count && out[index + 1] == 10 ? 32 : 0x21B5
            case 10: out[index] = 0x21B5
            case 9: out[index] = 32
            default: break
            }
        }
        if cut, let last = out.last, UTF16.isLeadSurrogate(last) { out.removeLast() }
        return String(decoding: out, as: UTF16.self) + (cut ? "…" : "")
    }
}

/// A menu item that runs a closure. The closure rides in `representedObject`,
/// which a copy retains, rather than a Swift property a bitwise copy wouldn't.
@MainActor private enum MenuAction {
    private final class Box: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }

    private final class Target: NSObject {
        @objc func run(_ sender: NSMenuItem) { (sender.representedObject as? Box)?.run() }
    }

    private static let target = Target()

    static func item(_ title: String, run: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(Target.run(_:)), keyEquivalent: "")
        item.target = target
        item.representedObject = Box(run)
        return item
    }
}

/// Follows a press as the mouse drags, until it's released: `step` gets the
/// latest drag, and again every 50 ms while the mouse holds still, so a drag
/// held past the edge keeps scrolling. The wait times out on its own rather
/// than using periodic events, which are process-wide.
@MainActor func trackDrag(in view: NSView, from event: NSEvent, step: (NSEvent) -> Void) {
    guard let window = view.window else { return }
    var last: NSEvent?
    while NSEvent.pressedMouseButtons & 1 != 0 {
        let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                    until: Date(timeIntervalSinceNow: 0.05), inMode: .eventTracking, dequeue: true)
        if next?.type == .leftMouseUp { break }
        if let next { last = next }
        if let last { step(last) }
    }
}

/// The grid's table: cells select with the mouse and keys as in a
/// spreadsheet, ⌘A selects everything and ⌘C copies the selection.
final class DelimitedTableView: NSTableView {
    weak var grid: DelimitedTableGridController?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let grid else { return super.mouseDown(with: event) }
        window?.makeFirstResponder(self)
        guard let cell = grid.cell(at: convert(event.locationInWindow, from: nil)) else { return }
        grid.pressCell(cell, extending: event.modifierFlags.contains(.shift))
        trackDrag(in: self, from: event) { [weak self] drag in
            guard let self, let grid = self.grid else { return }
            let point = self.convert(drag.locationInWindow, from: nil)
            grid.autoscroll(toward: point, horizontally: true)
            if let cell = grid.cell(at: point) { grid.dragCell(to: cell) }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let grid else { return super.menu(for: event) }
        let point = convert(event.locationInWindow, from: nil)
        if row(at: point) >= 0, column(at: point) >= 0 { grid.prepareMenu(cell: grid.cell(at: point), row: nil) }
        return grid.selection == nil ? nil : menu
    }

    override func keyDown(with event: NSEvent) {
        if grid?.handle(event) != true { super.keyDown(with: event) }
    }

    override func selectAll(_ sender: Any?) { grid?.selectAll() }

    @objc func copy(_ sender: Any?) { grid?.copySelection() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): grid?.selection != nil
        case #selector(selectAll(_:)): numberOfRows > 0 && numberOfColumns > 0
        default: super.validateUserInterfaceItem(item)
        }
    }
}

/// A row, and its share of the selection: a tint for a range of cells and
/// the outline around it, whose top and bottom edges draw only on its first
/// and last rows so a range reads as one rectangle.
final class DelimitedTableRowView: NSTableRowView {
    struct Slice: Equatable {
        var columns: ClosedRange<Int>
        var top: Bool
        var bottom: Bool
        var filled: Bool
    }

    static let ringWidth: CGFloat = 1.5

    var colors: DelimitedTableColors?
    var selection: Slice? { didSet { if selection != oldValue { needsDisplay = true } } }

    /// The selected columns' span across this row.
    var selectedRect: NSRect? {
        guard let selection, let table = superview as? NSTableView, selection.columns.upperBound < table.numberOfColumns
        else { return nil }
        let left = convert(table.rect(ofColumn: selection.columns.lowerBound), from: table).minX
        let right = convert(table.rect(ofColumn: selection.columns.upperBound), from: table).maxX
        return NSRect(x: left, y: bounds.minY, width: right - left, height: bounds.height)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard let colors, let selection, let rect = selectedRect else { return }
        Self.draw(selection, in: rect, flipped: isFlipped, colors: colors)
    }

    /// Tints a selection's span of a row and draws its outline: the sides
    /// that `right` and the slice's own edges say close it here.
    static func draw(_ selection: Slice, in rect: NSRect, flipped: Bool, colors: DelimitedTableColors, right: Bool = true) {
        if selection.filled {
            colors.selection.setFill()
            rect.fill()
        }
        let inset = ringWidth / 2
        // Edges in drawing order from the row's top, whichever way it's flipped.
        func y(fromTop distance: CGFloat) -> CGFloat { flipped ? rect.minY + distance : rect.maxY - distance }
        let top = y(fromTop: selection.top ? inset : 0), bottom = y(fromTop: rect.height - (selection.bottom ? inset : 0))
        let left = rect.minX + inset, rightX = right ? rect.maxX - inset : rect.maxX
        let path = NSBezierPath()
        path.move(to: NSPoint(x: left, y: top)); path.line(to: NSPoint(x: left, y: bottom))
        if right { path.move(to: NSPoint(x: rightX, y: top)); path.line(to: NSPoint(x: rightX, y: bottom)) }
        if selection.top { path.move(to: NSPoint(x: left, y: top)); path.line(to: NSPoint(x: rightX, y: top)) }
        if selection.bottom { path.move(to: NSPoint(x: left, y: bottom)); path.line(to: NSPoint(x: rightX, y: bottom)) }
        path.lineWidth = ringWidth
        colors.accent.setStroke()
        path.stroke()
    }
}

/// Row numbers: each record's place in the file, in a column pinned beside
/// the scroll view and drawn from the table's own row geometry, so the
/// numbers can't fall out of step with the rows. A bar marks rows with
/// comments; a press selects whole rows, a drag or ⇧-press more of them,
/// and a ⌘-press adds or removes one row.
final class DelimitedTableRowNumbers: NSView {
    weak var grid: DelimitedTableGridController?
    weak var scrollView: NSScrollView?
    weak var table: NSTableView?
    var colors: DelimitedTableColors? { didSet { needsDisplay = true } }
    private(set) var width: NSLayoutConstraint!
    var thickness: CGFloat {
        get { width.constant }
        set { width.constant = newValue }
    }
    let font = Typography.shared.font(size: 11, mono: true)

    /// The width that fits `digits`-digit numbers.
    func thickness(digits: Int) -> CGFloat {
        let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
        return max(32, ceil(CGFloat(digits) * digit) + 16)
    }

    init(scrollView: NSScrollView, table: NSTableView) {
        self.scrollView = scrollView
        self.table = table
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // Views don't clip by default (macOS 14), and the rect a view is
        // asked to draw can reach past its bounds into its neighbours.
        clipsToBounds = true
        width = widthAnchor.constraint(equalToConstant: 36)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Row numbers")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// The wheel scrolls the rows.
    override func scrollWheel(with event: NSEvent) { scrollView?.scrollWheel(with: event) }

    /// The row number at a display position, as drawn.
    func label(_ position: Int) -> String? { grid?.number(at: position).map(String.init) }

    /// Where rows show: below the header, beside the scroll view's content.
    private var rowArea: NSRect {
        guard let header = table?.headerView else { return bounds }
        let headerBottom = convert(header.bounds, from: header).maxY
        return NSRect(x: bounds.minX, y: headerBottom, width: bounds.width, height: max(0, bounds.maxY - headerBottom))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let colors else { return }
        let dirtyRect = dirtyRect.intersection(bounds)
        colors.header.setFill()
        dirtyRect.fill()
        let area = rowArea
        // Beside the header: its rule continues.
        colors.border.setFill()
        NSRect(x: dirtyRect.minX, y: area.minY - 1, width: dirtyRect.width, height: 1).fill()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: area).setClip()
        drawRows(in: dirtyRect.intersection(area), colors: colors)
        NSGraphicsContext.restoreGraphicsState()
        colors.border.setFill()
        NSRect(x: bounds.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
    }

    private func drawRows(in rect: NSRect, colors: DelimitedTableColors) {
        guard let grid, let table, !rect.isEmpty else { return }
        let rows = table.rows(in: table.visibleRect)
        guard rows.length > 0, rows.location != NSNotFound else { return }
        let selection = grid.selection
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        for position in rows.location..<NSMaxRange(rows) {
            // The row's height from the table; its width is this column's.
            let span = convert(table.rect(ofRow: position), from: table)
            let row = NSRect(x: bounds.minX, y: span.minY, width: bounds.width, height: span.height)
            guard row.intersects(rect) else { continue }
            let isSelected = selection?.containsRow(position) == true
            if isSelected {
                colors.selection.setFill()
                row.fill()
            }
            if grid.hasNotes(at: position) {
                colors.accent.setFill()
                NSRect(x: 3, y: row.minY + 4, width: 2, height: row.height - 8).fill()
            }
            guard let label = label(position) else { continue }
            let text = NSAttributedString(string: label, attributes: [
                .font: font, .foregroundColor: isSelected ? colors.accent : colors.muted, .paragraphStyle: paragraph])
            let height = ceil(text.size().height)
            text.draw(in: NSRect(x: 8, y: row.midY - height / 2, width: max(0, bounds.width - 16), height: height))
        }
    }

    /// The display position at a window point's height, or nil past the rows.
    private func position(at locationInWindow: NSPoint) -> Int? {
        guard let table, rowArea.contains(convert(locationInWindow, from: nil)) else { return nil }
        let point = table.convert(locationInWindow, from: nil)
        let row = table.row(at: NSPoint(x: table.visibleRect.minX + 1, y: point.y))
        return row >= 0 ? row : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let grid, let table else { return }
        window?.makeFirstResponder(table)
        guard let position = position(at: event.locationInWindow) else { return }
        let flags = event.modifierFlags
        grid.pressRow(position, extending: flags.contains(.shift), toggling: flags.contains(.command))
        // A ⌘-press picks one row; only a plain or ⇧ press drags out a run.
        guard !flags.contains(.command) else { return }
        trackDrag(in: self, from: event) { [weak self] drag in
            guard let self, let grid = self.grid, let table = self.table else { return }
            let point = table.convert(drag.locationInWindow, from: nil)
            grid.autoscroll(toward: point, horizontally: false)
            if let cell = grid.cell(at: NSPoint(x: 0, y: point.y)) { grid.dragRow(to: cell.position) }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let grid, let position = position(at: event.locationInWindow) else { return nil }
        window?.makeFirstResponder(table)
        grid.prepareMenu(cell: nil, row: position)
        return table?.menu
    }
}

/// The columns the person froze, kept at the grid's left edge once the
/// grid scrolls sideways past them, as a spreadsheet freezes columns. They
/// draw from the table's own geometry and the grid's values, where they'd
/// be unscrolled, so they can't fall out of step with the rows, and take
/// presses as the columns' own cells and titles would: to select, sort,
/// fit, resize and unfreeze.
final class DelimitedTableFrozenColumns: NSView {
    weak var grid: DelimitedTableGridController?
    weak var scrollView: NSScrollView?
    weak var table: NSTableView?
    var colors: DelimitedTableColors? { didSet { needsDisplay = true } }
    /// How near a title's right edge a press resizes its column.
    static let resizeMargin: CGFloat = 4

    init(scrollView: NSScrollView, table: NSTableView) {
        self.scrollView = scrollView
        self.table = table
        super.init(frame: .zero)
        clipsToBounds = true
        autoresizingMask = [.height]
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// The wheel scrolls the grid.
    override func scrollWheel(with event: NSEvent) { scrollView?.scrollWheel(with: event) }

    private var count: Int { grid?.frozenCount ?? 0 }

    /// Where the titles show: level with the table's header.
    var titleArea: NSRect {
        guard let header = table?.headerView else { return .zero }
        let span = convert(header.bounds, from: header)
        return NSRect(x: bounds.minX, y: span.minY, width: bounds.width, height: span.height)
    }

    /// Where a row shows: level with the table's.
    func rowRect(_ position: Int) -> NSRect? {
        guard let table else { return nil }
        let span = convert(table.rect(ofRow: position), from: table)
        return NSRect(x: bounds.minX, y: span.minY, width: bounds.width, height: span.height)
    }

    /// A frozen column's span, where it'd be unscrolled.
    func columnRect(_ column: Int) -> NSRect {
        guard let table else { return .zero }
        let span = table.rect(ofColumn: column)
        return NSRect(x: span.minX, y: bounds.minY, width: span.width, height: bounds.height)
    }

    /// The frozen column at a point in this view.
    private func column(at point: NSPoint) -> Int? {
        (0..<count).first { columnRect($0).minX <= point.x && point.x < columnRect($0).maxX }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let colors, let grid, let table, count > 0 else { return }
        let dirtyRect = dirtyRect.intersection(bounds)
        colors.surface.setFill()
        dirtyRect.fill()
        let title = titleArea
        let rows = table.rows(in: table.visibleRect)
        let frozen = 0...(count - 1)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: bounds.minX, y: title.maxY, width: bounds.width, height: max(0, bounds.maxY - title.maxY))).setClip()
        if rows.length > 0, rows.location != NSNotFound {
            for position in rows.location..<NSMaxRange(rows) {
                guard let row = rowRect(position), row.intersects(dirtyRect) else { continue }
                if let slice = grid.slice(position), slice.columns.overlaps(frozen) {
                    let first = columnRect(slice.columns.lowerBound)
                    let last = columnRect(min(slice.columns.upperBound, frozen.upperBound))
                    DelimitedTableRowView.draw(slice, in: NSRect(x: first.minX, y: row.minY, width: last.maxX - first.minX, height: row.height),
                                               flipped: true, colors: colors, right: slice.columns.upperBound <= frozen.upperBound)
                }
                for column in frozen {
                    guard let text = grid.text(position: position, column: column) else { continue }
                    let span = columnRect(column), height = ceil(text.size().height)
                    text.draw(with: NSRect(x: span.minX + 8, y: row.midY - height / 2, width: max(0, span.width - 16), height: height),
                              options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        if let header = table.headerView as? DelimitedTableHeaderView, header.columns.count >= count, title.intersects(dirtyRect) {
            colors.header.setFill()
            title.fill()
            for column in frozen {
                let span = columnRect(column)
                header.drawTitle(column, in: NSRect(x: span.minX, y: title.minY, width: span.width, height: title.height),
                                 colors: colors, divider: column < frozen.upperBound)
            }
            colors.border.setFill()
            NSRect(x: dirtyRect.minX, y: title.maxY - 1, width: dirtyRect.width, height: 1).fill()
        }
        // The edge the grid scrolls under.
        colors.border.setFill()
        NSRect(x: bounds.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
    }

    /// The display position at a window point's height, or nil past the rows.
    private func position(at locationInWindow: NSPoint) -> Int? {
        guard let table, convert(locationInWindow, from: nil).y >= titleArea.maxY else { return nil }
        let point = table.convert(locationInWindow, from: nil)
        let row = table.row(at: NSPoint(x: table.visibleRect.minX + 1, y: point.y))
        return row >= 0 ? row : nil
    }

    /// The frozen column whose title's right edge is at a point, for resizing.
    private func edge(at point: NSPoint) -> Int? {
        guard titleArea.contains(point) else { return nil }
        return (0..<count).first { abs(columnRect($0).maxX - point.x) <= Self.resizeMargin }
    }

    override func resetCursorRects() {
        let title = titleArea
        for column in 0..<count {
            addCursorRect(NSRect(x: columnRect(column).maxX - Self.resizeMargin, y: title.minY,
                                 width: Self.resizeMargin * 2, height: title.height), cursor: .resizeLeftRight)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let grid, let table else { return }
        let point = convert(event.locationInWindow, from: nil)
        if titleArea.contains(point) { return pressTitle(event, at: point) }
        window?.makeFirstResponder(table)
        guard let position = position(at: event.locationInWindow), let column = column(at: point) else { return }
        grid.pressCell(.init(position: position, column: column), extending: event.modifierFlags.contains(.shift))
        trackDrag(in: self, from: event) { [weak self] drag in
            guard let self, let grid = self.grid, let table = self.table else { return }
            let point = table.convert(drag.locationInWindow, from: nil)
            grid.autoscroll(toward: point, horizontally: true)
            if let cell = grid.cell(at: point) { grid.dragCell(to: cell) }
        }
    }

    /// A press on a title: on its right edge a double-click fits the
    /// column and a drag resizes it; elsewhere a click sorts by it.
    private func pressTitle(_ event: NSEvent, at point: NSPoint) {
        guard let grid, let table else { return }
        guard let edge = edge(at: point) else {
            if let column = column(at: point) { grid.sort(column) }
            return
        }
        if event.clickCount == 2 { return grid.fit(edge) }
        let resized = table.tableColumns[edge]
        let start = event.locationInWindow.x, width = resized.width
        trackDrag(in: self, from: event) { drag in
            resized.width = min(resized.maxWidth, max(resized.minWidth, width + drag.locationInWindow.x - start))
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let grid else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        guard let column = column(at: point) else { return nil }
        if titleArea.contains(point) { return grid.columnMenu(column) }
        guard let position = position(at: event.locationInWindow) else { return nil }
        window?.makeFirstResponder(table)
        grid.prepareMenu(cell: .init(position: position, column: column), row: nil)
        return table?.menu
    }
}

/// One value: a single truncated line, find matches tinted.
final class DelimitedTableCell: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("delimited-cell")
    private(set) var label = NSTextField(labelWithString: "")
    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.cell?.usesSingleLineMode = true
        label.cell?.truncatesLastVisibleLine = true
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ text: NSAttributedString) {
        label.attributedStringValue = text
        setAccessibilityLabel(text.string)
    }

    /// A value as a cell shows it.
    static func text(_ text: String, font: NSFont, colors: DelimitedTableColors, alignsRight: Bool,
                     marks: [Range<Int>], current: Range<Int>?) -> NSAttributedString {
        let shown = DelimitedTableGridController.oneLine(text)
        // Alignment rides in the text: a field's own alignment yields to it.
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignsRight ? .right : .left
        paragraph.lineBreakMode = .byTruncatingTail
        let string = NSMutableAttributedString(string: shown,
            attributes: [.font: font, .foregroundColor: colors.text, .paragraphStyle: paragraph])
        let length = string.length
        for range in marks + (current.map { [$0] } ?? []) where range.lowerBound < length {
            let clipped = NSRange(location: range.lowerBound, length: min(range.upperBound, length) - range.lowerBound)
            string.addAttribute(.backgroundColor, value: range == current ? colors.current : colors.match, range: clipped)
        }
        return string
    }

    override func layout() {
        super.layout()
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 8, y: (bounds.height - height) / 2, width: max(0, bounds.width - 16), height: height)
    }
}

/// The header row, drawn here rather than by its cells: titles on the
/// theme's raised surface with the sort direction and Find's matches, a
/// rule under it, and a double-click on a divider fits the column to what shows.
final class DelimitedTableHeaderView: NSTableHeaderView {
    struct Column: Equatable {
        var title: String
        var alignsRight: Bool
    }

    var colors: DelimitedTableColors? { didSet { needsDisplay = true } }
    var columns: [Column] = [] { didSet { needsDisplay = true } }
    /// The sorted column and its arrow.
    var sort: (column: Int, arrow: String)? { didSet { needsDisplay = true } }
    /// Find's matches in each column's title, and the current one.
    var marks: [Int: (all: [Range<Int>], current: Range<Int>?)] = [:] { didSet { needsDisplay = true } }
    var fit: ((Int) -> Void)?
    var columnMenu: ((Int) -> NSMenu?)?

    func clearMarks() { if !marks.isEmpty { marks = [:] } }

    override func draw(_ dirtyRect: NSRect) {
        guard let colors, let tableView else { return super.draw(dirtyRect) }
        let dirtyRect = dirtyRect.intersection(bounds)
        colors.header.setFill()
        dirtyRect.fill()
        for index in tableView.columnIndexes(in: dirtyRect) where columns.indices.contains(index) {
            drawTitle(index, in: headerRect(ofColumn: index), colors: colors)
        }
        colors.border.setFill()
        NSRect(x: dirtyRect.minX, y: bounds.maxY - 1, width: dirtyRect.width, height: 1).fill()
    }

    /// Draws a column's title in `rect`, and the divider after it.
    func drawTitle(_ index: Int, in rect: NSRect, colors: DelimitedTableColors, divider: Bool = true) {
        let font = Typography.shared.font(size: 12, weight: .semibold)
        if divider {
            colors.border.setFill()
            NSRect(x: rect.maxX - 1, y: rect.minY + 7, width: 1, height: rect.height - 14).fill()
        }
        let height = ceil(font.boundingRectForFont.height)
        title(index, font: font, colors: colors).draw(in: NSRect(x: rect.minX + 8, y: rect.midY - height / 2,
                                                          width: max(0, rect.width - 16), height: height))
    }

    /// A right-click on a title: what to freeze.
    override func menu(for event: NSEvent) -> NSMenu? {
        let index = column(at: convert(event.locationInWindow, from: nil))
        return index >= 0 ? columnMenu?(index) : nil
    }

    /// A column's title as drawn.
    func title(_ index: Int, font: NSFont, colors: DelimitedTableColors) -> NSAttributedString {
        let column = columns[index]
        let arrow = sort?.column == index ? sort?.arrow : nil
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.alignment = column.alignsRight ? .right : .left
        let title = NSMutableAttributedString(string: column.title,
            attributes: [.font: font, .foregroundColor: arrow == nil ? colors.text : colors.accent, .paragraphStyle: paragraph])
        let length = title.length
        let marks = marks[index]
        for range in (marks?.all ?? []) + (marks?.current.map { [$0] } ?? []) where range.lowerBound < length {
            let clipped = NSRange(location: range.lowerBound, length: min(range.upperBound, length) - range.lowerBound)
            title.addAttribute(.backgroundColor, value: range == marks?.current ? colors.current : colors.match, range: clipped)
        }
        if let arrow {
            title.append(NSAttributedString(string: " " + arrow,
                attributes: [.font: font, .foregroundColor: colors.accent, .paragraphStyle: paragraph]))
        }
        return title
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let tableView {
            let point = convert(event.locationInWindow, from: nil)
            for column in 0..<tableView.numberOfColumns where abs(headerRect(ofColumn: column).maxX - point.x) <= 4 {
                fit?(column)
                return
            }
        }
        super.mouseDown(with: event)
    }
}
