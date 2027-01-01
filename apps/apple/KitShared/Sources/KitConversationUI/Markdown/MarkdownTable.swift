import SwiftUI

/// A table in an answer: a tinted semibold header over rows divided by
/// hairlines. Columns are sized to what they hold and wrap to fit; a table
/// whose columns still don't fit scrolls sideways on its own.
public struct MarkdownTable<Cell: View, Scroller: View>: View {
    @Environment(\.conversationTheme) private var theme
    private let grid: MarkdownTableGrid<Cell>
    private let scroller: (MarkdownTableGrid<Cell>) -> Scroller

    /// - Parameters:
    ///   - columns: Each column's alignment.
    ///   - rows: How many rows follow the header.
    ///   - cell: The text at a row, or nil for the header, and a column. It
    ///     sets its own font, 3 points between its lines, and their alignment.
    ///   - scroller: The app's horizontal scroll view around the grid.
    public init(columns: [HorizontalAlignment], rows: Int, @ViewBuilder cell: @escaping (_ row: Int?, _ column: Int) -> Cell,
                @ViewBuilder scroller: @escaping (MarkdownTableGrid<Cell>) -> Scroller) {
        grid = MarkdownTableGrid(columns: columns, rows: rows, cell: cell)
        self.scroller = scroller
    }

    /// The table's size depends only on the width it's offered, never on
    /// which container encloses it, so a lazy stack measures a table off
    /// screen exactly as it lays it out on screen.
    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        ViewThatFits(in: .horizontal) {
            grid
            scroller(grid)
        }
        .background(theme.surface)
        .clipShape(shape)
        .overlay(shape.strokeBorder(theme.border, lineWidth: 1))
    }
}

/// The rows of a `MarkdownTable`, as wide as it's offered or as its columns
/// at their narrowest.
public struct MarkdownTableGrid<Cell: View>: View {
    @Environment(\.conversationTheme) private var theme
    let columns: [HorizontalAlignment]
    let rows: Int
    let cell: (Int?, Int) -> Cell

    public var body: some View {
        MarkdownTableLayout(columns: columns.count) {
            row(nil)
            ForEach(0..<rows, id: \.self) { index in
                Rectangle().fill(theme.border).frame(height: 1)
                row(index)
            }
        }
    }

    private func row(_ row: Int?) -> some View {
        ForEach(columns.indices, id: \.self) { column in
            let alignment = Alignment(horizontal: columns[column], vertical: .top)
            cell(row, column)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: alignment)
                // 10-point insets, and half the 3 points the app leaves
                // between lines, as the boards' line boxes have.
                .padding(.horizontal, 10).padding(.vertical, 11.5)
                // Fill the row, so the header is one band when its cells
                // wrap to different heights.
                .frame(maxHeight: .infinity, alignment: alignment)
                .background(row == nil ? theme.text.opacity(0.05) : .clear)
        }
    }
}

/// How wide a table's columns are, from how wide each would be unwrapped.
enum MarkdownTableSizing {
    /// The narrowest a column wraps to, with its insets. A column that needs
    /// less, such as numbers or short labels, never wraps.
    static let narrowestWrapped: CGFloat = 140

    /// Whole-point widths, so the cells' edges meet on a pixel; the last
    /// column takes what's left of `offered`. Spare room is shared in
    /// proportion to what each column holds, and a shortfall in proportion
    /// to what each could give up. With nothing offered, or too little,
    /// columns are at their narrowest.
    static func widths(ideal: [CGFloat], offered: CGFloat?) -> [CGFloat] {
        let ideal = ideal.map { $0.rounded(.up) }
        let narrowest = ideal.map { min($0, narrowestWrapped) }
        let least = narrowest.reduce(0, +), most = ideal.reduce(0, +)
        guard let offered, offered > least, most > 0 else { return narrowest }
        var widths = if offered >= most {
            ideal.map { ($0 * offered / most).rounded(.down) }
        } else {
            zip(ideal, narrowest).map { ($1 + ($0 - $1) * (offered - least) / (most - least)).rounded(.down) }
        }
        widths[widths.count - 1] += offered - widths.reduce(0, +)
        return widths
    }
}

/// Lays out rows of `columns` cells with a rule between each two. A row is
/// as tall as its tallest cell, and every cell in it is offered that height.
private struct MarkdownTableLayout: Layout {
    let columns: Int

    struct Measured {
        var widths: [CGFloat]
        var rows: [CGFloat]
        var size: CGSize {
            CGSize(width: widths.reduce(0, +), height: rows.reduce(0, +) + CGFloat(max(0, rows.count - 1)))
        }
    }

    struct Cache {
        var ideal: [CGFloat]?
        /// By the width offered, or nil for none. `ViewThatFits` asks for
        /// both before the table is placed.
        var measured: [CGFloat?: Measured] = [:]
    }

    private var stride: Int { columns + 1 }

    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        measure(subviews, offered: proposal.width, cache: &cache).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let measured = measure(subviews, offered: proposal.width, cache: &cache)
        var y = bounds.minY
        for (row, height) in measured.rows.enumerated() {
            if row > 0 {
                subviews[row * stride - 1].place(at: CGPoint(x: bounds.minX, y: y),
                                                 proposal: ProposedViewSize(width: measured.size.width, height: 1))
                y += 1
            }
            var x = bounds.minX
            for (column, width) in measured.widths.enumerated() {
                subviews[row * stride + column].place(at: CGPoint(x: x, y: y),
                                                      proposal: ProposedViewSize(width: width, height: height))
                x += width
            }
            y += height
        }
    }

    private func measure(_ subviews: Subviews, offered: CGFloat?, cache: inout Cache) -> Measured {
        let offered = offered.flatMap { $0.isFinite ? $0 : nil }
        if let measured = cache.measured[offered] { return measured }
        guard columns > 0 else { return Measured(widths: [], rows: []) }
        let rows = (subviews.count + 1) / stride
        let ideal = cache.ideal ?? (0..<columns).map { column in
            (0..<rows).map { subviews[$0 * stride + column].sizeThatFits(.unspecified).width }.max() ?? 0
        }
        let widths = MarkdownTableSizing.widths(ideal: ideal, offered: offered)
        let measured = Measured(widths: widths, rows: (0..<rows).map { row in
            widths.enumerated().map { column, width in
                subviews[row * stride + column].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
            }.max() ?? 0
        })
        cache.ideal = ideal
        // A window being resized offers a new width each frame.
        if cache.measured.count > 3 { cache.measured = [:] }
        cache.measured[offered] = measured
        return measured
    }
}
