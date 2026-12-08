import Foundation

/// The rows of a table chosen for a comment, as the line view chooses
/// lines: a tap on a row number takes its row, and the handle under it
/// drags down over more. A comment covers one range of the file's lines,
/// so the rows run on in file order; in a sorted table the handle stops
/// at the first row that doesn't follow the one above it in the file.
enum TableRowSelection {
    /// The display positions from `start` down toward `target`, as far as
    /// each row follows the one above it in the file and their lines fit
    /// in a comment. `row` gives a position's file-order row, and `lines`
    /// a row's 1-based source lines.
    static func extend(from start: Int, toward target: Int, row: (Int) -> Int?,
                       lines: (Int) -> ClosedRange<Int>, maximumLines: Int) -> ClosedRange<Int> {
        guard let first = row(start) else { return start...start }
        let firstLine = lines(first).lowerBound
        var end = start, previous = first
        while end < target, let next = row(end + 1), next == previous + 1,
              lines(next).upperBound - firstLine < maximumLines {
            end += 1
            previous = next
        }
        return start...end
    }

    /// The source lines of the rows at `positions`, when they run on in
    /// the file.
    static func lines(_ positions: ClosedRange<Int>, row: (Int) -> Int?,
                      lines: (Int) -> ClosedRange<Int>) -> ClosedRange<Int>? {
        let rows = positions.compactMap(row)
        guard rows.count == positions.count, let first = rows.first, let last = rows.last,
              rows.elementsEqual(first...last) else { return nil }
        return lines(first).lowerBound...lines(last).upperBound
    }

    /// The run of display positions a comment's lines show as, when they
    /// show as one run; the handle hangs under its last.
    static func run(_ positions: [Int]) -> ClosedRange<Int>? {
        guard let first = positions.first, let last = positions.last, last - first == positions.count - 1 else { return nil }
        return first...last
    }
}
