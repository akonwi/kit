import Foundation
import KitClient
import Testing
import UIKit
@testable import Kit

/// A CSV or TSV file's table on iPhone: where its parts sit as it scrolls,
/// what its rows are numbered, and what its titles and values offer.
@MainActor
struct TableGridTests {
    private typealias Geometry = TableGridGeometry
    private static let height = Geometry.rowHeight

    private func geometry(rows: Int = 100) -> Geometry {
        Geometry(widths: [60, 80, 100, 120, 140, 160], gutter: 40, rows: rows)
    }

    @Test func theHeaderAndRowNumbersStayInViewAsTheValuesScroll() {
        let geometry = geometry()
        #expect(geometry.lefts == [40, 100, 180, 280, 400, 540, 700])
        #expect(geometry.contentSize == CGSize(width: 700, height: Geometry.headerHeight + 100 * Self.height))

        let rest = CGPoint.zero
        #expect(geometry.frame(IndexPath(item: 0, section: 0), visible: rest, frozen: 0)
                == CGRect(x: 0, y: 0, width: 40, height: Geometry.headerHeight))
        #expect(geometry.frame(IndexPath(item: 2, section: 3), visible: rest, frozen: 0)
                == CGRect(x: 100, y: Geometry.headerHeight + 2 * Self.height, width: 80, height: Self.height))

        // Scrolled both ways: the header stays at the top and the row numbers at the left.
        let scrolled = CGPoint(x: 150, y: 400)
        #expect(geometry.frame(IndexPath(item: 3, section: 0), visible: scrolled, frozen: 0).origin == CGPoint(x: 180, y: 400))
        #expect(geometry.frame(IndexPath(item: 0, section: 5), visible: scrolled, frozen: 0).origin
                == CGPoint(x: 150, y: Geometry.headerHeight + 4 * Self.height))
        #expect(geometry.frame(IndexPath(item: 1, section: 5), visible: scrolled, frozen: 0).minX == 40)
        // The corner over everything, then the header, the row numbers, and the values.
        #expect(geometry.zIndex(IndexPath(item: 0, section: 0), frozen: 0) == 5)
        #expect(geometry.zIndex(IndexPath(item: 2, section: 0), frozen: 0) == 3)
        #expect(geometry.zIndex(IndexPath(item: 0, section: 4), frozen: 0) == 2)
        #expect(geometry.zIndex(IndexPath(item: 2, section: 4), frozen: 0) == 0)
    }

    @Test func aNarrowTableSharesTheRoomLeftAmongItsColumns() {
        #expect(Geometry.filling(300, widths: [50, 100, 50]) == [75, 150, 75])
        // Whole points, with what's over in the last.
        #expect(Geometry.filling(100, widths: [30, 30, 30]) == [33, 33, 34])
        // A column the person sized stays so, unless they've sized them all.
        #expect(Geometry.filling(300, widths: [50, 100, 50], sized: [1]) == [100, 100, 100])
        #expect(Geometry.filling(300, widths: [50, 100, 50], sized: [0, 1, 2]) == [50, 100, 150])
        // One that's as wide as the view, or wider, scrolls at its own widths.
        #expect(Geometry.filling(150, widths: [50, 100, 50]) == [50, 100, 50])
    }

    @Test func aTableFillsItsViewAndFillsItAgainWhenTurned() async {
        let (controller, _) = await controller("name,count,note\nitem 1,1,fine\nitem 2,2,fine\n")
        for width: CGFloat in [402, 874, 402] {
            controller.collection.frame = CGRect(x: 0, y: 0, width: width, height: 600)
            controller.collection.layoutIfNeeded()
            #expect(controller.layout.geometry.contentSize.width == controller.layout.viewWidth)
        }
    }

    @Test func onlyWhatShowsIsLaidOutWithTheHeaderAndRowNumbers() {
        let geometry = geometry(rows: 100_000)
        #expect(geometry.columns(crossing: 0, 99) == 0..<1)
        #expect(geometry.columns(crossing: 150, 300) == 1..<4)
        #expect(geometry.columns(crossing: 690, 900) == 5..<6)
        #expect(geometry.rows(crossing: Geometry.headerHeight + 10 * Self.height, Geometry.headerHeight + 12 * Self.height - 1) == 10..<12)
        #expect(geometry.rows(crossing: 0, 1e9) == 0..<100_000)

        let rect = CGRect(x: 150, y: Geometry.headerHeight + 50 * Self.height, width: 150, height: 2 * Self.height - 1)
        let items = geometry.items(in: rect, frozen: 0)
        // The header row and two rows, each with its number and columns 1 to 3.
        #expect(items.count == 3 * 4)
        #expect(Set(items.map(\.section)) == [0, 51, 52])
        #expect(Set(items.map(\.item)) == [0, 2, 3, 4])
        // Frozen columns come along wherever the view is.
        #expect(Set(geometry.items(in: rect, frozen: 2).map(\.item)) == [0, 1, 2, 3, 4])
    }

    @Test func frozenColumnsStayInViewUnlessTheyLeaveTooLittleRoom() {
        let geometry = geometry()
        #expect(geometry.frozen(2, viewWidth: 402) == 2)
        #expect(geometry.frozen(6, viewWidth: 2_000) == 0)
        #expect(geometry.frozen(3, viewWidth: 402) == 0)
        let scrolled = CGPoint(x: 300, y: 0)
        #expect(geometry.frame(IndexPath(item: 1, section: 2), visible: scrolled, frozen: 2).minX == 340)
        #expect(geometry.frame(IndexPath(item: 2, section: 2), visible: scrolled, frozen: 2).minX == 400)
        #expect(geometry.frame(IndexPath(item: 3, section: 2), visible: scrolled, frozen: 2).minX == 180)
        #expect(geometry.zIndex(IndexPath(item: 2, section: 2), frozen: 2) == 1)
        #expect(geometry.zIndex(IndexPath(item: 2, section: 0), frozen: 2) == 4)
    }

    @Test func aCellIsBroughtIntoViewClearOfWhatStaysPut() {
        let geometry = geometry()
        let size = CGSize(width: 300, height: 400)
        // Column 4 (400–540) sits past the right edge: it ends at the view's.
        #expect(geometry.scroll(toShow: 0, column: 4, from: .zero, size: size, frozen: 0).x == CGFloat(240))
        // Back to column 1 (100–180) from far right: clear of the 40-point row numbers.
        #expect(geometry.scroll(toShow: 0, column: 1, from: CGPoint(x: 300, y: 0), size: size, frozen: 0).x == CGFloat(60))
        // With two frozen (40–180), column 2 clears them, and a frozen column needs no scroll.
        #expect(geometry.scroll(toShow: 0, column: 2, from: CGPoint(x: 300, y: 0), size: size, frozen: 2).x == CGFloat(0))
        #expect(geometry.scroll(toShow: 0, column: 0, from: CGPoint(x: 300, y: 0), size: size, frozen: 2).x == 300)
        // A row below shows at the bottom, one above under the header, and centred in the middle.
        #expect(geometry.scroll(toShow: 20, column: nil, from: .zero, size: size, frozen: 0).y
                == Geometry.headerHeight + 21 * Self.height - 400)
        #expect(geometry.scroll(toShow: 5, column: nil, from: CGPoint(x: 0, y: 2_000), size: size, frozen: 0).y
                == 5 * Self.height)
        let centred = geometry.scroll(toShow: 50, column: nil, from: .zero, size: size, frozen: 0, center: true).y
        #expect(centred + Geometry.headerHeight + (400 - Geometry.headerHeight) / 2 == Geometry.headerHeight + 50.5 * Self.height)
    }

    private func controller(_ source: String, comment: ((ClosedRange<Int>) -> Void)? = nil) async
        -> (TableGridController, DelimitedTableModel) {
        let model = DelimitedTableModel()
        await model.load(.init(source: source, format: .csv, truncated: false))
        let controller = TableGridController()
        controller.collection.frame = CGRect(x: 0, y: 0, width: 402, height: 700)
        controller.update(grid(model, comment: comment, link: TableGridLink()))
        return (controller, model)
    }

    private func grid(_ model: DelimitedTableModel, comment: ((ClosedRange<Int>) -> Void)? = nil,
                      selected: ClosedRange<Int>? = nil, link: TableGridLink) -> TableGrid {
        TableGrid(model: model, tableID: model.tableID, version: model.version, frozen: model.frozenColumns,
                  comment: comment, selected: selected, link: link)
    }

    private func titles(_ elements: [UIMenuElement]) -> [[String]] {
        elements.compactMap { ($0 as? UIMenu)?.children.compactMap { ($0 as? UIAction)?.title } }
    }

    @Test func rowsAreNumberedInTheFileAndKeepTheirNumberWhenSorted() async {
        let (controller, model) = await controller("Order,Notes\nA-105,\"Deliver after 4,\nuse west door\"\nA-104,x\nA-106,y\n")
        #expect((0..<3).compactMap(controller.number) == [1, 2, 3])
        #expect(controller.collection.numberOfSections == 4)
        await model.cycleSort(0)?.value
        controller.update(grid(model, link: TableGridLink()))
        #expect((0..<3).compactMap(controller.number) == [2, 1, 3])
        #expect(controller.text(position: 0, column: 0).string == "A-104")
        #expect(controller.text(position: 1, column: 1).string == "Deliver after 4,↵use west door")
    }

    @Test func aTitleSortsSizesAndFreezesItsColumn() async {
        let (controller, model) = await controller("Order,Units,Notes\nA-105,2,x\nA-104,10,y\n")
        #expect(titles(controller.headerItems(1)) == [
            ["Sort Ascending", "Sort Descending", "File Order"], ["Column Width…", "Fit Width"], ["Freeze Through Units"]])
        controller.sort(1, .descending)
        await model.sorting?.value
        #expect(model.sort == .init(column: 1, direction: .descending))
        #expect(model.order == [1, 0])
        controller.sort(1, nil)
        await model.sorting?.value
        #expect(model.sort == nil)

        model.freezeColumns(2)
        #expect(titles(controller.headerItems(0)) == [
            ["Sort Ascending", "Sort Descending", "File Order"], ["Column Width…", "Fit Width"],
            ["Freeze Through Order", "Unfreeze Columns"]])
        // The last column can't be frozen: one always scrolls.
        #expect(titles(controller.headerItems(2)).last == ["Unfreeze Columns"])

        // The scroll indicators run beside what scrolls: below the titles,
        // and past the row numbers and the frozen columns.
        let geometry = controller.layout.geometry
        #expect(controller.collection.verticalScrollIndicatorInsets.top == TableGridGeometry.headerHeight)
        model.freezeColumns(0)
        controller.update(grid(model, link: TableGridLink()))
        #expect(controller.collection.horizontalScrollIndicatorInsets.left == geometry.gutter)
        model.freezeColumns(1)
        controller.update(grid(model, link: TableGridLink()))
        #expect(controller.collection.horizontalScrollIndicatorInsets.left == geometry.lefts[1])

        controller.setWidth(10_000, column: 2)
        #expect(controller.widths[2] == TableGridController.widestWidth)
        controller.setWidth(1, column: 2)
        #expect(controller.widths[2] == TableGridController.minimumWidth)
    }

    @Test func aPressOnAValueCopiesItOrItsRowOrCommentsOnTheRowsLines() async {
        var commented: [ClosedRange<Int>] = []
        let (controller, model) = await controller("Order,Notes\nA-105,\"two\nlines\"\nA-104,x\n", comment: { commented.append($0) })
        #expect(controller.actions(position: 0, column: 1).map(\.title) == ["Copy Cell", "Copy Row as TSV", "Comment on Row"])
        #expect(controller.actions(position: 0, column: nil).map(\.title) == ["Copy Row as TSV", "Comment on Row"])
        await model.cycleSort(0)?.value
        controller.update(grid(model, comment: { commented.append($0) }, link: TableGridLink()))
        // Sorted, the first row is A-104 on line 4, and the next the record on lines 2–3.
        controller.actions(position: 0, column: 0).last?.run()
        controller.actions(position: 1, column: nil).last?.run()
        #expect(commented == [4...4, 2...3])

        // A file outside the session's folder takes no comments.
        let (viewOnly, _) = await self.controller("A\n1\n")
        #expect(viewOnly.actions(position: 0, column: 0).map(\.title) == ["Copy Cell", "Copy Row as TSV"])
    }

    @Test func chosenRowsRunOnInTheFileAndFitInAComment() {
        // Ten one-line rows from line 2; sorted, the rows show as 3, 4, 5, 9, 1.
        let lines = { (row: Int) in row + 2...row + 2 }
        let fileOrder = { (position: Int) in (0..<10).contains(position) ? position : nil }
        #expect(TableRowSelection.extend(from: 2, toward: 5, row: fileOrder, lines: lines, maximumLines: 100) == 2...5)
        #expect(TableRowSelection.extend(from: 8, toward: 20, row: fileOrder, lines: lines, maximumLines: 100) == 8...9)
        #expect(TableRowSelection.extend(from: 2, toward: 0, row: fileOrder, lines: lines, maximumLines: 100) == 2...2)
        #expect(TableRowSelection.lines(2...5, row: fileOrder, lines: lines) == 4...7)

        let sorted = [3, 4, 5, 9, 1]
        let sortedOrder = { (position: Int) in sorted.indices.contains(position) ? sorted[position] : nil }
        #expect(TableRowSelection.extend(from: 0, toward: 4, row: sortedOrder, lines: lines, maximumLines: 100) == 0...2)
        #expect(TableRowSelection.lines(0...2, row: sortedOrder, lines: lines) == 5...7)
        #expect(TableRowSelection.lines(0...3, row: sortedOrder, lines: lines) == nil)

        // Rows of three lines each: four fit in twelve lines, not five.
        let threeLines = { (row: Int) in 3 * row + 2...3 * row + 4 }
        #expect(TableRowSelection.extend(from: 0, toward: 9, row: fileOrder, lines: threeLines, maximumLines: 12) == 0...3)

        #expect(TableRowSelection.run([4, 5, 6]) == 4...6)
        #expect(TableRowSelection.run([4, 6]) == nil)
    }

    @Test func aTapOnARowNumberChoosesItsRowAndTheHandleTakesInMore() async {
        var commented: [ClosedRange<Int>] = []
        let (controller, model) = await controller("Order,Notes\nA-105,\"two\nlines\"\nA-104,x\nA-106,y\n",
                                                   comment: { commented.append($0) })
        let height = TableGridGeometry.rowHeight, top = TableGridGeometry.headerHeight
        #expect(controller.handle.isHidden)
        controller.collectionView(controller.collection, didSelectItemAt: IndexPath(item: 0, section: 1))
        #expect(commented == [2...3])

        // With the comment open on the first row, the handle hangs under its number.
        controller.update(grid(model, comment: { commented.append($0) }, selected: 2...3, link: TableGridLink()))
        #expect(!controller.handle.isHidden)
        #expect(controller.handle.center == CGPoint(x: controller.layout.geometry.gutter, y: top + height))
        #expect(controller.handle.accessibilityValue == "1 row")
        controller.handle.accessibilityIncrement()
        #expect(commented == [2...3, 2...4])

        // Sorted Z to A, the rows show as A-106, A-105, A-104: A-105 and
        // A-104 run on in the file, A-106 and A-105 don't.
        await model.cycleSort(0)?.value
        await model.cycleSort(0)?.value
        #expect(model.order == [2, 0, 1])
        controller.update(grid(model, comment: { commented.append($0) }, selected: 2...3, link: TableGridLink()))
        #expect(controller.handle.center.y == top + 2 * height)
        controller.handle.accessibilityIncrement()
        #expect(commented.last == 2...4)
        controller.update(grid(model, comment: { commented.append($0) }, selected: 5...5, link: TableGridLink()))
        controller.handle.accessibilityIncrement()
        #expect(commented.count == 3)
    }

    @Test func theRowBeingCommentedOnStaysInViewWhenTheKeyboardTakesRoom() async {
        let source = "Order\n" + (1...40).map { "A-\($0)\n" }.joined()
        let (controller, model) = await controller(source, comment: { _ in })
        controller.collection.layoutIfNeeded()
        controller.update(grid(model, comment: { _ in }, selected: 12...12, link: TableGridLink()))
        #expect(controller.collection.contentOffset.y == 0)
        controller.collection.frame.size.height = 300
        controller.collection.layoutIfNeeded()
        // Line 12 is the eleventh row. The twelfth's bottom edge meets the
        // table's, leaving room for the handle.
        #expect(controller.collection.contentOffset.y
            == TableGridGeometry.headerHeight + 12 * TableGridGeometry.rowHeight - 300)
    }
}
