import AppKit
import Testing
@testable import Kit

/// The grid in a window, for what only its AppKit views show: how the
/// mouse, keys and row numbers select, how a selection draws, and how
/// values align.
@MainActor struct DelimitedTableGridTests {
    private func grid(_ model: DelimitedTableModel, comment: ((ClosedRange<Int>) -> Void)? = { _ in },
                      selectionChanged: @escaping (IndexSet?) -> Void = { _ in }) -> DelimitedTableGrid {
        DelimitedTableGrid(model: model, version: model.version, tableID: model.tableID, theme: MicaTheme(dark: false),
                           find: nil, findState: .init(), reveal: nil, revealed: { _ in }, notes: [], comment: comment,
                           selectionChanged: selectionChanged)
    }

    private func host(_ model: DelimitedTableModel, comment: ((ClosedRange<Int>) -> Void)? = { _ in })
        async throws -> (DelimitedTableGridController, NSWindow) {
        let controller = DelimitedTableGridController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.container.frame = window.contentLayoutRect
        controller.container.autoresizingMask = [.width, .height]
        window.contentView = controller.container
        controller.update(grid(model, comment: comment))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        return (controller, window)
    }

    private func host(rows: Int, columns: Int = 4) async throws -> (DelimitedTableGridController, NSWindow) {
        let model = DelimitedTableModel()
        let header = (0..<columns).map { "Column \($0)" }.joined(separator: ",")
        let source = header + "\n" + (1...rows).map { row in (0..<columns).map { "r\(row)c\($0)" }.joined(separator: ",") }
            .joined(separator: "\n")
        await model.load(.init(source: source, format: .csv, truncated: false))
        return try await host(model)
    }

    private typealias Selection = DelimitedTableSelection
    private typealias Cell = DelimitedTableSelection.Cell

    private func slices(_ controller: DelimitedTableGridController) -> [Int: DelimitedTableRowView.Slice] {
        var slices: [Int: DelimitedTableRowView.Slice] = [:]
        controller.table.enumerateAvailableRowViews { view, row in
            if let slice = (view as? DelimitedTableRowView)?.selection { slices[row] = slice }
        }
        return slices
    }

    private func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                         context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
    }

    @Test func aDraggedRangeIsOneOutlinedRectangleAcrossItsRows() async throws {
        let (controller, window) = try await host(rows: 20)
        defer { window.close() }
        controller.pressCell(.init(position: 2, column: 1), extending: false)
        controller.dragCell(to: .init(position: 4, column: 2))
        window.displayIfNeeded()
        #expect(controller.selection == Selection(anchor: .init(position: 2, column: 1), active: .init(position: 4, column: 2)))
        #expect(slices(controller) == [
            2: .init(columns: 1...2, top: true, bottom: false, filled: true),
            3: .init(columns: 1...2, top: false, bottom: false, filled: true),
            4: .init(columns: 1...2, top: false, bottom: true, filled: true),
        ])
        let row = controller.table.rowView(atRow: 3, makeIfNecessary: false) as? DelimitedTableRowView
        let first = controller.table.rect(ofColumn: 1), last = controller.table.rect(ofColumn: 2)
        #expect(row?.selectedRect == NSRect(x: first.minX, y: 0, width: last.maxX - first.minX,
                                             height: DelimitedTableGridController.rowHeight))

        controller.pressCell(.init(position: 6, column: 0), extending: true)
        #expect(controller.selection?.rows == 2...6)
        #expect(controller.selection?.columns == 0...1)
        controller.pressCell(.init(position: 6, column: 0), extending: false)
        window.displayIfNeeded()
        #expect(slices(controller) == [6: .init(columns: 0...0, top: true, bottom: true, filled: false)])
    }

    @Test func rowNumbersSelectWholeRowsAndNumberEachRecord() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "Name,Note\nb,\"two\nlines\"\na,x\nc,y\n", format: .csv, truncated: false))
        let (controller, window) = try await host(model)
        defer { window.close() }
        let numbers = controller.rowNumbers
        // The file's rows from 1, whatever lines a value spans.
        #expect((0..<3).map(numbers.label) == ["1", "2", "3"])
        var reported: [IndexSet?] = []
        controller.update(grid(model, selectionChanged: { reported.append($0) }))

        controller.pressRow(1, extending: false)
        #expect(controller.selection == Selection(anchor: .init(position: 1, column: 0), active: .init(position: 1, column: 1)))
        controller.pressRow(2, extending: true)
        #expect(controller.selection?.rows == 1...2)
        #expect(controller.selection?.columns == 0...1)
        #expect(reported == [IndexSet(integer: 1), IndexSet(integersIn: 1...2)])
        #expect(controller.table.selectedRowIndexes == IndexSet(integersIn: 1...2))
        controller.pressCell(.init(position: 2, column: 1), extending: false)
        controller.prepareMenu(cell: nil, row: 2)
        #expect(controller.selection == .rows(2, 2, in: .init(rows: 3, columns: 2)))
        controller.table.deselectAll(nil)
        #expect(controller.selection == nil)

        await model.cycleSort(0)?.value
        controller.update(grid(model))
        #expect((0..<3).map(numbers.label) == ["2", "1", "3"])

        // Comments still take the record's lines in the file, whatever its number.
        var commented: [ClosedRange<Int>] = []
        controller.update(grid(model, comment: { commented.append($0) }))
        let menu = try #require(controller.table.menu)
        for position in [1, 0] {
            controller.pressRow(position, extending: false)
            controller.menuNeedsUpdate(menu)
            menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "Comment on Row" }))
        }
        #expect(commented == [2...3, 4...4])
    }

    @Test func commandClickedRowsAreEachOutlinedAndActOnlyOnThemselves() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "Name\na\nb\nc\nd\ne\nf\n", format: .csv, truncated: false))
        let (controller, window) = try await host(model)
        defer { window.close() }
        controller.pressRow(1, extending: false)
        controller.pressRow(2, extending: false, toggling: true)
        controller.pressRow(4, extending: false, toggling: true)
        window.displayIfNeeded()
        #expect(controller.selection?.rowSet == IndexSet([1, 2, 4]))
        #expect(controller.table.selectedRowIndexes == IndexSet([1, 2, 4]))
        #expect(slices(controller) == [
            1: .init(columns: 0...0, top: true, bottom: false, filled: true),
            2: .init(columns: 0...0, top: false, bottom: true, filled: true),
            4: .init(columns: 0...0, top: true, bottom: true, filled: true),
        ])
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == ["Copy"])

        controller.pressRow(5, extending: true)
        #expect(controller.selection?.rowSet == IndexSet([1, 2, 4, 5]))
        controller.pressRow(2, extending: false, toggling: true)
        #expect(controller.selection?.rowSet == IndexSet([1, 4, 5]))
        controller.pressCell(.init(position: 3, column: 0), extending: false)
        #expect(controller.selection == Selection(.init(position: 3, column: 0)))
    }

    @Test func rowNumbersStayPinnedBesideTheRowsAsTheGridScrollsSideways() async throws {
        let (controller, window) = try await host(rows: 30, columns: 30)
        defer { window.close() }
        let numbers = controller.rowNumbers, container = controller.container, table = controller.table
        let header = try #require(table.headerView)
        #expect(numbers.frame.minX == 0)
        #expect(container.convert(table.rect(ofColumn: 0), from: table).minX == numbers.frame.maxX)
        #expect(container.convert(header.headerRect(ofColumn: 0), from: header).minX == numbers.frame.maxX)
        let row = numbers.convert(table.rect(ofRow: 0), from: table)
        #expect(row.minY == numbers.convert(header.bounds, from: header).maxY)

        table.scrollColumnToVisible(29)
        window.displayIfNeeded()
        #expect(controller.scroll.contentView.bounds.minX > 0)
        #expect(numbers.frame.minX == 0)
        #expect(numbers.convert(table.rect(ofRow: 0), from: table).minY == row.minY)

        table.scrollRowToVisible(29)
        window.displayIfNeeded()
        #expect(numbers.convert(table.rect(ofRow: 29), from: table).maxY == numbers.bounds.maxY)
    }

    @Test func frozenColumnsStayInViewAsTheGridScrollsSideways() async throws {
        let (controller, window) = try await host(rows: 30, columns: 30)
        defer { window.close() }
        let frozen = controller.frozenColumns, table = controller.table, scroll = controller.scroll, clip = scroll.contentView
        let header = try #require(table.headerView)
        // Nothing freezes until it's chosen.
        controller.select(Selection(.init(position: 2, column: 20)), reveal: true)
        #expect(clip.bounds.minX > 0)
        #expect(frozen.isHidden)
        #expect(controller.columnMenu(0)?.items.map(\.title) == ["Freeze First Column"])
        let menu = try #require(controller.columnMenu(1))
        #expect(menu.items.map(\.title) == ["Freeze Columns Through Column 1"])
        menu.performActionForItem(at: 0)
        #expect(controller.frozenCount == 2)
        #expect(controller.columnMenu(1)?.items.map(\.title) == ["Unfreeze Columns"])
        #expect(controller.columnMenu(29)?.items.map(\.title) == ["Unfreeze Columns"])
        #expect(controller.columnMenu(0)?.items.map(\.title) == ["Freeze First Column", "Unfreeze Columns"])

        window.displayIfNeeded()
        #expect(!frozen.isHidden)
        #expect(frozen.frame == NSRect(x: 0, y: 0, width: table.rect(ofColumn: 1).maxX, height: scroll.bounds.height))
        #expect(frozen.titleArea == frozen.convert(header.bounds, from: header).intersection(frozen.bounds))
        #expect(frozen.rowRect(3)?.minY == frozen.convert(table.rect(ofRow: 3), from: table).minY)
        // A revealed column clears the frozen ones.
        controller.select(Selection(.init(position: 2, column: 10)), reveal: true)
        #expect(scroll.convert(table.rect(ofColumn: 10), from: table).minX >= frozen.frame.maxX)
        // Under the frozen columns, a point is theirs.
        let y = table.rect(ofRow: 3).midY
        #expect(controller.cell(at: NSPoint(x: clip.bounds.minX + 4, y: y)) == Cell(position: 3, column: 0))
        #expect(controller.cell(at: NSPoint(x: clip.bounds.minX + frozen.columnRect(1).midX, y: y)) == Cell(position: 3, column: 1))
        // Past them, a point is the column that shows there, not one scrolled under them.
        let next = NSPoint(x: clip.bounds.minX + frozen.frame.width + 4, y: y)
        let shown = table.column(at: next)
        #expect(shown > 1)
        #expect(controller.cell(at: next) == Cell(position: 3, column: shown))
        // A drag from a frozen column into the scrolled ones selects the columns between.
        controller.pressCell(.init(position: 3, column: 1), extending: false)
        controller.dragCell(to: Cell(position: 5, column: 20))
        #expect(controller.selection?.columns == 1...20)
        #expect(controller.selection?.rows == 3...5)
        // A frozen column needs no scrolling to show.
        let scrolled = clip.bounds.minX
        controller.select(Selection(.init(position: 3, column: 0)), reveal: true)
        #expect(clip.bounds.minX == scrolled)

        // They draw their values and their share of the selection, as the table would.
        window.displayIfNeeded()
        let image = try #require(frozen.bitmapImageRepForCachingDisplay(in: frozen.bounds))
        frozen.cacheDisplay(in: frozen.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / frozen.bounds.width
        func colors(in rect: NSRect) -> Set<String> {
            var seen: Set<String> = []
            for y in stride(from: rect.minY, to: rect.maxY, by: 0.5) {
                for x in stride(from: rect.minX, to: rect.maxX, by: 0.5) {
                    guard let color = image.colorAt(x: Int(x * scale), y: Int(y * scale)) else { continue }
                    seen.insert(String(format: "%.2f %.2f %.2f", color.redComponent, color.greenComponent, color.blueComponent))
                }
            }
            return seen
        }
        let row3 = try #require(frozen.rowRect(3)), row4 = try #require(frozen.rowRect(4))
        func cell(_ row: NSRect, _ column: Int) -> NSRect {
            let span = frozen.columnRect(column)
            return NSRect(x: span.minX, y: row.minY, width: span.width - 2, height: row.height)
        }
        #expect(colors(in: cell(row4, 0).insetBy(dx: 4, dy: 4)).count > 2)
        #expect(colors(in: cell(row4, 1).insetBy(dx: 4, dy: 4)).count > 2)
        // The selected cell's outline.
        #expect(!colors(in: cell(row3, 0)).isSubset(of: colors(in: cell(row4, 0))))

        // Moving to the first column that scrolls brings it clear, back to the start.
        controller.select(Selection(.init(position: 3, column: 2)), reveal: true)
        #expect(clip.bounds.minX == 0)
        #expect(frozen.isHidden)

        // Frozen columns too wide to leave room to scroll scroll with the rest.
        table.tableColumns[0].width = clip.bounds.width * 0.75
        controller.select(Selection(.init(position: 3, column: 20)), reveal: true)
        #expect(clip.bounds.minX > 0)
        #expect(controller.frozenWidth == 0)
        #expect(frozen.isHidden)

        controller.columnMenu(0)?.performActionForItem(at: 1)
        #expect(controller.frozenCount == 0)
    }

    @Test func rowNumbersPaintTheirNumbersAndSelectionInsideTheirOwnColumn() async throws {
        let (controller, window) = try await host(rows: 30)
        defer { window.close() }
        let numbers = controller.rowNumbers, table = controller.table
        controller.pressRow(1, extending: false)
        window.displayIfNeeded()
        #expect(numbers.clipsToBounds)
        #expect(numbers.frame.width == numbers.thickness(digits: 2))
        let image = try #require(numbers.bitmapImageRepForCachingDisplay(in: numbers.bounds))
        numbers.cacheDisplay(in: numbers.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / numbers.bounds.width
        func colors(in rect: NSRect) -> Set<String> {
            var seen: Set<String> = []
            for y in stride(from: rect.minY + 1, to: rect.maxY - 1, by: 1) {
                for x in stride(from: rect.minX + 1, to: rect.maxX - 2, by: 1) {
                    // NSBitmapImageRep rows run top down, as this flipped view's do.
                    guard let color = image.colorAt(x: Int(x * scale), y: Int(y * scale)) else { continue }
                    seen.insert(String(format: "%.2f %.2f %.2f", color.redComponent, color.greenComponent, color.blueComponent))
                }
            }
            return seen
        }
        func row(_ position: Int) -> NSRect {
            let span = numbers.convert(table.rect(ofRow: position), from: table)
            return NSRect(x: 0, y: span.minY, width: numbers.bounds.width, height: span.height)
        }
        let header = NSRect(x: 0, y: 2, width: numbers.bounds.width, height: row(0).minY - 4)
        #expect(colors(in: header).count == 1)
        // A number's glyphs on the column's fill, and the selected row's own fill.
        #expect(colors(in: row(0)).count > 2)
        #expect(colors(in: row(0)).intersection(colors(in: row(1))).count < colors(in: row(0)).count)

        // Each row ends in the line the header ends in, here and across the table.
        func color(_ image: NSBitmapImageRep, _ point: NSPoint, scale: CGFloat) -> String? {
            image.colorAt(x: Int(point.x * scale), y: Int(point.y * scale)).map {
                String(format: "%.2f %.2f %.2f", $0.redComponent, $0.greenComponent, $0.blueComponent)
            }
        }
        let rule = try #require(color(image, NSPoint(x: 4, y: row(0).minY - 0.5), scale: scale))
        #expect(color(image, NSPoint(x: 4, y: row(2).maxY - 0.5), scale: scale) == rule)
        #expect(color(image, NSPoint(x: 4, y: row(2).maxY - 2.5), scale: scale) != rule)
        let rowView = try #require(table.rowView(atRow: 2, makeIfNecessary: false))
        let rows = try #require(rowView.bitmapImageRepForCachingDisplay(in: rowView.bounds))
        rowView.cacheDisplay(in: rowView.bounds, to: rows)
        let rowScale = CGFloat(rows.pixelsWide) / rowView.bounds.width
        let bottom = rowView.isFlipped ? rowView.bounds.maxY - 0.5 : rowView.bounds.minY + 0.5
        // A bitmap's rows run top down.
        let lineY = rowView.isFlipped ? bottom : rowView.bounds.maxY - bottom
        #expect(color(rows, NSPoint(x: rowView.bounds.midX, y: lineY), scale: rowScale) == rule)
    }

    @Test func keysMoveAndExtendTheSelectionLikeASpreadsheet() async throws {
        let (controller, window) = try await host(rows: 50, columns: 30)
        defer { window.close() }
        let size = DelimitedTableSelection.Size(rows: 50, columns: 30)
        controller.pressCell(.init(position: 0, column: 0), extending: false)
        #expect(controller.handle(key(125, .shift, in: window)))
        #expect(controller.handle(key(124, .shift, in: window)))
        #expect(controller.selection == Selection(anchor: .init(position: 0, column: 0), active: .init(position: 1, column: 1)))
        #expect(controller.handle(key(49, .shift, in: window)))
        #expect(controller.selection?.isWholeRows(in: size) == true)
        #expect(controller.selection?.rows == 0...1)
        #expect(controller.handle(key(53, in: window)))
        #expect(controller.selection == Selection(.init(position: 1, column: 29)))
        #expect(controller.handle(key(123, .command, in: window)))
        #expect(controller.selection == Selection(.init(position: 1, column: 0)))
        #expect(controller.handle(key(125, .command, in: window)))
        #expect(controller.selection == Selection(.init(position: 49, column: 0)))
        #expect(controller.table.rows(in: controller.table.visibleRect).contains(49))
        #expect(controller.handle(key(124, .command, in: window)))
        let visible = controller.table.visibleRect, last = controller.table.rect(ofColumn: 29)
        #expect(last.maxX <= visible.maxX + 0.5)
        #expect(controller.handle(key(48, in: window)))
        #expect(controller.selection == Selection(.init(position: 49, column: 29)))
        #expect(!controller.handle(key(53, in: window)))
        controller.selectAll()
        #expect(controller.selection == .all(size))
    }

    @Test func theSelectionFollowsItsRecordWhenSorted() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "Name\nc\na\nb\n", format: .csv, truncated: false))
        let (controller, window) = try await host(model)
        defer { window.close() }
        controller.pressCell(.init(position: 1, column: 0), extending: false)
        await model.cycleSort(0)?.value
        controller.update(grid(model))
        #expect(controller.selection == Selection(.init(position: 0, column: 0)))
    }

    @Test func theMenuCopiesTheSelectionAndCommentsOnRowsWholeInTheFile() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "Name,Units\nc,3\na,1\nb,2\n", format: .csv, truncated: false))
        var commented: [ClosedRange<Int>] = []
        let (controller, window) = try await host(model, comment: { commented.append($0) })
        defer { window.close() }
        func titles() -> [String] {
            let menu = NSMenu()
            controller.menuNeedsUpdate(menu)
            return menu.items.map(\.title)
        }
        controller.pressCell(.init(position: 1, column: 1), extending: false)
        #expect(titles() == ["Copy", "Copy Row", "", "Comment on Row"])
        controller.pressRow(0, extending: false)
        controller.pressRow(1, extending: true)
        #expect(titles() == ["Copy", "", "Comment on Rows"])
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        menu.performActionForItem(at: 2)
        #expect(commented == [2...3])

        await model.cycleSort(1)?.value
        controller.update(grid(model, comment: { commented.append($0) }))
        // Sorted a, b, c: b and c are the file's third and first records.
        controller.pressRow(1, extending: false)
        controller.pressRow(2, extending: true)
        #expect(titles() == ["Copy"])
    }

    @Test func numbersLineUpOnTheRightUnderTheirHeader() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "Name,Units\nwidget,5\ngear,120\n", format: .csv, truncated: false))
        let (controller, window) = try await host(model)
        defer { window.close() }
        func alignment(_ column: Int, _ row: Int) -> NSTextAlignment? {
            let cell = controller.table.view(atColumn: column, row: row, makeIfNecessary: false) as? DelimitedTableCell
            let text = cell?.label.attributedStringValue
            return (text?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment
        }
        #expect([alignment(0, 0), alignment(0, 1)] == [.left, .left])
        #expect([alignment(1, 0), alignment(1, 1)] == [.right, .right])
        #expect((controller.table.headerView as? DelimitedTableHeaderView)?.columns
            == [.init(title: "Name", alignsRight: false), .init(title: "Units", alignsRight: true)])
    }
}
