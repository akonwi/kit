import CoreGraphics
import Foundation

/// Where a table's parts sit in its grid. The header row and the row
/// numbers stay in view, with the columns the person froze, while the rest
/// scrolls both ways. Positions are in the grid's content, whose origin is
/// the header's top-left corner; `visible` is the top-left of what shows.
///
/// Items are addressed as a collection view's: section 0 is the header and
/// section `position + 1` the row at that display position; item 0 is the
/// row number and item `column + 1` that column.
struct TableGridGeometry: Equatable {
    static let rowHeight: CGFloat = 44
    static let headerHeight: CGFloat = 44
    /// The room frozen columns must leave for the rest to scroll through.
    static let scrollRoom: CGFloat = 160

    let widths: [CGFloat]
    let gutter: CGFloat
    let rows: Int
    /// Each column's left edge, after the row numbers, and one past the last.
    let lefts: [CGFloat]

    init(widths: [CGFloat], gutter: CGFloat, rows: Int) {
        self.widths = widths
        self.gutter = gutter
        self.rows = rows
        var lefts = [gutter]
        lefts.reserveCapacity(widths.count + 1)
        for width in widths { lefts.append(lefts[lefts.count - 1] + width) }
        self.lefts = lefts
    }

    /// `widths` with the room a narrow table leaves in `width` shared out,
    /// so the table fills it. Columns the person `sized` keep their width,
    /// unless they've sized them all: then the last takes the room.
    static func filling(_ width: CGFloat, widths: [CGFloat], sized: Set<Int> = []) -> [CGFloat] {
        let room = width - widths.reduce(0, +)
        guard room > 0, let last = widths.indices.last else { return widths }
        let free = widths.indices.filter { !sized.contains($0) }
        let sharing = free.isEmpty ? [last] : free
        let total = sharing.reduce(0) { $0 + widths[$1] }
        var filled = widths, left = room
        for column in sharing {
            let share = column == sharing[sharing.count - 1] ? left : floor(room * widths[column] / total)
            filled[column] += share
            left -= share
        }
        return filled
    }

    var contentSize: CGSize {
        CGSize(width: lefts[lefts.count - 1], height: Self.headerHeight + CGFloat(rows) * Self.rowHeight)
    }

    /// How many of the `chosen` first columns stay in view at `viewWidth`:
    /// none when they'd leave too little room to scroll the rest.
    func frozen(_ chosen: Int, viewWidth: CGFloat) -> Int {
        guard chosen > 0, chosen < widths.count, lefts[chosen] <= viewWidth - Self.scrollRoom else { return 0 }
        return chosen
    }

    /// The columns any of `minX...maxX` crosses.
    func columns(crossing minX: CGFloat, _ maxX: CGFloat) -> Range<Int> {
        guard !widths.isEmpty, maxX > gutter else { return 0..<0 }
        // The last column whose left edge is at or before x.
        func column(at x: CGFloat) -> Int {
            var low = 0, high = widths.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if lefts[middle] <= x { low = middle } else { high = middle - 1 }
            }
            return low
        }
        return column(at: max(minX, gutter))..<(column(at: maxX) + 1)
    }

    /// The display positions any of `minY...maxY` crosses.
    func rows(crossing minY: CGFloat, _ maxY: CGFloat) -> Range<Int> {
        guard rows > 0 else { return 0..<0 }
        let first = Int(max(0, (minY - Self.headerHeight) / Self.rowHeight))
        let last = Int(max(0, (maxY - Self.headerHeight) / Self.rowHeight))
        return min(first, rows)..<min(last + 1, rows)
    }

    /// The items that show in `rect`: the header and the row numbers for
    /// what it crosses, and the frozen columns whatever the scroll.
    func items(in rect: CGRect, frozen: Int) -> [IndexPath] {
        let rowRange = rows(crossing: rect.minY, rect.maxY)
        let crossed = columns(crossing: rect.minX, rect.maxX)
        let columns = Array(0..<min(frozen, widths.count)) + crossed.filter { $0 >= frozen }
        var items: [IndexPath] = []
        items.reserveCapacity((rowRange.count + 1) * (columns.count + 1))
        for section in [0] + rowRange.map({ $0 + 1 }) {
            items.append(IndexPath(item: 0, section: section))
            for column in columns { items.append(IndexPath(item: column + 1, section: section)) }
        }
        return items
    }

    /// An item's frame, kept in view where it stays put.
    func frame(_ item: IndexPath, visible: CGPoint, frozen: Int) -> CGRect {
        let y = item.section == 0 ? max(0, visible.y) : Self.headerHeight + CGFloat(item.section - 1) * Self.rowHeight
        let height = item.section == 0 ? Self.headerHeight : Self.rowHeight
        guard item.item > 0 else { return CGRect(x: max(0, visible.x), y: y, width: gutter, height: height) }
        let column = item.item - 1
        let left = lefts[column]
        let x = column < frozen ? max(left, visible.x + left) : left
        return CGRect(x: x, y: y, width: widths[column], height: height)
    }

    /// Which item draws over which: the scrolling cells, then the frozen
    /// columns, the row numbers, the header, and the corner over all.
    func zIndex(_ item: IndexPath, frozen: Int) -> Int {
        let pinnedColumn = item.item == 0 || item.item - 1 < frozen
        let base = item.item == 0 ? 2 : pinnedColumn ? 1 : 0
        return item.section == 0 ? 3 + base : base
    }

    /// Where to scroll so the cell at `position` and `column` shows clear of
    /// the header, row numbers and frozen columns, from `visible` in a view
    /// of `size`. A frozen column needs no scrolling sideways; `center`
    /// brings its row to the middle.
    func scroll(toShow position: Int, column: Int?, from visible: CGPoint, size: CGSize, frozen: Int,
                center: Bool = false) -> CGPoint {
        var target = visible
        if let column, column >= frozen, widths.indices.contains(column) {
            // Clear of the row numbers and frozen columns.
            let cleared = lefts[frozen]
            let left = lefts[column], right = lefts[column + 1]
            if left < visible.x + cleared { target.x = left - cleared }
            else if right > visible.x + size.width { target.x = min(left - cleared, right - size.width) }
        }
        if position >= 0 {
            let top = Self.headerHeight + CGFloat(position) * Self.rowHeight
            let bottom = top + Self.rowHeight
            if center {
                target.y = top + Self.rowHeight / 2 - Self.headerHeight - (size.height - Self.headerHeight) / 2
            } else if top < visible.y + Self.headerHeight {
                target.y = top - Self.headerHeight
            } else if bottom > visible.y + size.height {
                target.y = bottom - size.height
            }
        }
        let content = contentSize
        target.x = min(max(0, target.x), max(0, content.width - size.width))
        target.y = min(max(0, target.y), max(0, content.height - size.height))
        return target
    }
}
