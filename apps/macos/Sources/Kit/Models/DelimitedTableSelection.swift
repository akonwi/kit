import Foundation

/// The cells selected in a table, a rectangle in display order: the cell
/// the selection started from and the cell that moves when it's extended
/// (with ⇧-click, a drag or ⇧-arrows). Rows and columns are zero-based
/// display positions; whole rows are a rectangle across every column, or,
/// picked with ⌘-click, any set of whole rows.
struct DelimitedTableSelection: Equatable {
    struct Cell: Equatable {
        var position: Int
        var column: Int
    }

    /// A table's shape, which every selection stays inside.
    struct Size: Equatable {
        var rows: Int
        var columns: Int
    }

    var anchor: Cell
    var active: Cell
    /// Whole rows picked with ⌘-click that aren't one run; nil for a rectangle.
    private(set) var picked: IndexSet?

    init(_ cell: Cell) {
        anchor = cell
        active = cell
    }

    init(anchor: Cell, active: Cell) {
        self.anchor = anchor
        self.active = active
    }

    /// Every cell of a table; nil for one without any.
    static func all(_ size: Size) -> Self? {
        guard size.rows > 0, size.columns > 0 else { return nil }
        return Self(anchor: .init(position: 0, column: 0), active: .init(position: size.rows - 1, column: size.columns - 1))
    }

    /// Rows `first` through `last` across every column, the cell that moves on `last`.
    static func rows(_ first: Int, _ last: Int, in size: Size) -> Self? {
        guard size.rows > 0, size.columns > 0 else { return nil }
        return Self(anchor: .init(position: first, column: 0), active: .init(position: last, column: size.columns - 1))
            .clamped(to: size)
    }

    /// The first through the last selected row.
    var rows: ClosedRange<Int> {
        if let picked, let first = picked.first, let last = picked.last { return first...last }
        return min(anchor.position, active.position)...max(anchor.position, active.position)
    }
    /// Every selected row.
    var rowSet: IndexSet { picked ?? IndexSet(integersIn: rows) }
    var columns: ClosedRange<Int> { min(anchor.column, active.column)...max(anchor.column, active.column) }
    var isSingleCell: Bool { picked == nil && anchor == active }

    func containsRow(_ position: Int) -> Bool { picked?.contains(position) ?? rows.contains(position) }
    func contains(_ cell: Cell) -> Bool { containsRow(cell.position) && columns.contains(cell.column) }

    /// Whether the selection spans every column of `size`.
    func isWholeRows(in size: Size) -> Bool { columns == 0...max(0, size.columns - 1) }

    /// Whole rows `rows` of a table, the cell that moves on `active`.
    static func rows(_ rows: IndexSet, active: Int, in size: Size) -> Self? {
        let rows = rows.filteredIndexSet { $0 >= 0 && $0 < size.rows }
        guard let first = rows.first, let last = rows.last, size.columns > 0 else { return nil }
        let active = rows.contains(active) ? active : last
        // One run of rows is a rectangle, anchored at one end and active at
        // the other: the first when that's the row just picked, else the last.
        if rows.count == last - first + 1 {
            return active == first ? Self.rows(last, first, in: size) : Self.rows(first, last, in: size)
        }
        var selection = Self(anchor: .init(position: active, column: 0), active: .init(position: active, column: size.columns - 1))
        selection.picked = rows
        return selection
    }

    /// ⌘-click on a row: adds it to the whole rows selected, or takes it away;
    /// nil once none are left. Cells that aren't whole rows give way to it.
    func togglingRow(_ position: Int, in size: Size) -> Self? {
        var rows = isWholeRows(in: size) ? rowSet : IndexSet()
        if rows.contains(position) { rows.remove(position) } else { rows.insert(position) }
        let active = rows.contains(position) ? position : rows.integerLessThan(position) ?? rows.first ?? position
        return Self.rows(rows, active: active, in: size)
    }

    /// ⇧-click on a row: the rows from the anchor to it, added to any picked with ⌘.
    func extendingRows(to position: Int, in size: Size) -> Self? {
        let run = IndexSet(integersIn: min(anchor.position, position)...max(anchor.position, position))
        guard let picked else { return Self.rows(anchor.position, position, in: size) }
        var selection = Self.rows(picked.union(run), active: position, in: size)
        if selection?.picked != nil { selection?.anchor.position = anchor.position }
        return selection
    }

    /// Moves the active cell by whole rows and columns, stopping at the
    /// table's edges. Extending keeps the anchor; otherwise the selection
    /// becomes the moved cell alone.
    func moved(rows: Int, columns: Int, extending: Bool, in size: Size) -> Self {
        let cell = Cell(position: active.position + rows, column: active.column + columns)
        return (extending ? Self(anchor: anchor, active: cell) : Self(cell)).clamped(to: size)
    }

    /// The selection's rows across every column.
    func wholeRows(in size: Size) -> Self {
        if picked != nil { return self }
        return Self(anchor: .init(position: anchor.position, column: 0),
             active: .init(position: active.position, column: max(0, size.columns - 1))).clamped(to: size)
    }

    /// The selection's columns down every row.
    func wholeColumns(in size: Size) -> Self {
        Self(anchor: .init(position: 0, column: anchor.column),
             active: .init(position: max(0, size.rows - 1), column: active.column)).clamped(to: size)
    }

    func clamped(to size: Size) -> Self {
        func clamp(_ cell: Cell) -> Cell {
            Cell(position: min(max(0, cell.position), max(0, size.rows - 1)),
                 column: min(max(0, cell.column), max(0, size.columns - 1)))
        }
        var clamped = Self(anchor: clamp(anchor), active: clamp(active))
        clamped.picked = picked?.filteredIndexSet { $0 < size.rows }
        if clamped.picked?.isEmpty == true { clamped.picked = nil }
        return clamped
    }
}
