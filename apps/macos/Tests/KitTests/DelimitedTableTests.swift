import Foundation
import KitClient
import Testing
@testable import Kit

struct DelimitedTableTests {
    @Test func quotedRecordsKeepTheirSourceLinesAfterSorting() async throws {
        let source = "\u{FEFF}Order,Units,Notes\r\nA-104,10,Backorder\r\nA-105,2,\"Deliver after 4,\r\nuse \"\"west door\"\"\"\r\nA-106,24\r\nA-107,,Ready\r\nA-108,2,Ready"
        let table = try await DelimitedTable.parse(source, as: .csv)
        #expect(table.rowCount == 5)
        #expect(table.columnCount == 3)
        #expect(table.header?.lines == 1...1)
        #expect(table.record(1).lines == 3...4)
        #expect(table.records(intersecting: 4...5) == 2..<4)
        #expect(table.records(intersecting: 20...22).isEmpty)
        #expect(try await table.copyRow(1) == "A-105\t2\t\"Deliver after 4,\r\nuse \"\"west door\"\"\"")
        #expect(try await table.copyRow(2) == "A-106\t24\t")
        #expect(try await table.sorted(by: 1, direction: .ascending) == [1, 4, 0, 2, 3])
        #expect(try await table.sorted(by: 1, direction: .descending) == [2, 0, 1, 4, 3])
    }

    @Test func blocksCopyAsTSVInTheOrderGiven() async throws {
        let table = try await DelimitedTable.parse("A,B,C\n1,\"x\ty\",z\n2,\"q\"\"r\",s\n", as: .csv)
        #expect(try await table.copyBlock(rows: [1, 0], columns: 1...2) == "\"q\"\"r\"\ts\n\"x\ty\"\tz")
        #expect(try await table.copyBlock(rows: [0], columns: 0...0) == "1")
        #expect(try await table.copyBlock(rows: [0, 7], columns: 2...9) == "z")
    }

    @Test func displayedRowsCopyInDisplayOrder() async throws {
        let table = try await DelimitedTable.parse("A\n1\n2\n3\n4\n", as: .csv)
        #expect(try await table.copyBlock(order: [3, 2, 1, 0], positions: IndexSet([0, 2]), columns: 0...0) == "4\n2")
    }

    @Test func integralSortKeepsPrecisionBeyondDouble() async throws {
        let table = try await DelimitedTable.parse("ID\n9007199254740993\n9007199254740992\n-4", as: .csv)
        #expect(try await table.sorted(by: 0, direction: .ascending) == [2, 1, 0])
    }

    @Test func emptyAndRaggedTSV() async throws {
        #expect(DelimitedTable.Format(path: "export.TSV") == .tsv)
        let empty = try await DelimitedTable.parse("\u{FEFF}", as: .tsv)
        #expect(empty.header == nil)
        let headerOnly = try await DelimitedTable.parse("Key\tValue\n", as: .tsv)
        #expect(headerOnly.header?.lines == 1...1)
        #expect(headerOnly.rowCount == 0)
        let ragged = try await DelimitedTable.parse("Key\tValue\n1\t\"a\tb\"\tx\n2\t", as: .tsv)
        #expect(ragged.columnCount == 3)
        #expect(try await ragged.copyRow(0) == "1\t\"a\tb\"\tx")
        #expect(try await ragged.copyRow(1) == "2\t\t")
    }

    @Test func malformedInputIsNotTheSameAsADownloadCut() async throws {
        let broken = "Key,Value\n1,OK\n2,\"not done\n"
        await #expect(throws: DelimitedTable.ParseError.unclosedQuote(line: 3)) {
            try await DelimitedTable.parse(broken, as: .csv)
        }
        await #expect(throws: DelimitedTable.ParseError.afterQuote(line: 2)) {
            try await DelimitedTable.parse("a,b\n1,\"x\"!", as: .csv, truncated: true)
        }
        let cut = try await DelimitedTable.parse(broken, as: .csv, truncated: true)
        #expect(cut.rowCount == 1)
        #expect(cut.partial == .bytes)
        #expect(cut.records(intersecting: 3...4).isEmpty)
        let byteCut = try await DelimitedTable.parse("Key\n1\n😀\n", as: .csv, limits: .init(bytes: 8))
        #expect(byteCut.partial == .bytes)
        #expect(try await byteCut.copyRow(0) == "1")
    }

    @Test func sourceLinesCountLFAndCRLFButNotQuotedCR() async throws {
        let table = try await DelimitedTable.parse("Name\r\n\"first\rsecond\"\nlast", as: .csv)
        #expect(table.record(0).lines == 2...2)
        #expect(table.record(1).lines == 3...3)
        #expect(table.cell(0, in: table.record(0)) == "first\rsecond")
        await #expect(throws: DelimitedTable.ParseError.bareCarriageReturn(line: 1)) {
            try await DelimitedTable.parse("Name\rfirst", as: .csv)
        }
        let cut = try await DelimitedTable.parse("Name\nfirst\r\n", as: .csv, limits: .init(bytes: 11))
        #expect(cut.partial == .bytes)
        #expect(cut.rowCount == 0)
    }

    @Test func findIndexFollowsDisplayOrderAndMapsBack() async throws {
        let table = try await DelimitedTable.parse("Note,Units\n😀 West,10\nwest,2\nwestward,1", as: .csv)
        let order = try await table.sorted(by: 1, direction: .ascending)
        let index = try await table.findIndex(order: order)
        #expect(index.pieces == ["Note", "Units", "westward", "1", "west", "2", "😀 West", "10"])
        let found = FileFind.search(index.pieces, query: "west", options: .init(wholeWord: true))
        #expect(found.matches == [.init(piece: 4, range: 0..<4), .init(piece: 6, range: 3..<7)])
        #expect(index.cell(of: 1) == .init(position: -1, column: 1))
        #expect(index.cell(of: 6) == .init(position: 2, column: 0))
        #expect(index.piece(position: 1, column: 1) == 5)
        #expect(index.piece(position: 1, column: 2) == nil)
    }

    @Test func columnHintsSampleWidthsAndNumbers() async throws {
        let table = try await DelimitedTable.parse("ID,Name,Blank\n1,Ada,\n22.5,Grace Hopper,\n,Linus", as: .csv)
        #expect(try await table.columnHints() == [.init(characters: 4, numeric: true), .init(characters: 12, numeric: false),
                                                  .init(characters: 5, numeric: false)])
    }

    @Test func shapeBudgetsNeverPublishAHalfRecord() async throws {
        let input = "h1,h2\na,b\nx,y,z\np,q\n"
        for (limits, reason) in [
            (DelimitedTable.Limits(rows: 1), DelimitedTable.Partial.rows),
            (.init(columns: 2), .columns),
            (.init(cells: 5), .cells)
        ] {
            let table = try await DelimitedTable.parse(input, as: .csv, limits: limits)
            #expect(table.partial == reason)
            #expect(table.rowCount == 1)
            #expect(try await table.copyRow(0) == "a\tb")
        }
    }

    @Test func oversizedFieldKeepsCompletePrefix() async throws {
        let table = try await DelimitedTable.parse("h\nok\n\"far too long\"\nlast\n", as: .csv, limits: .init(fieldBytes: 4))
        #expect(table.partial == .fieldBytes)
        #expect(table.rowCount == 1)
        #expect(try await table.copyRow(0) == "ok")
    }

    @Test func anOrdinaryHundredThousandRowExportShowsWhole() async throws {
        let row = "A-000001,Customer 1,12,3.50,NE,Ready\n"
        let header = "Order,Customer,Units,Price,Region,Notes\n"
        let whole = try await DelimitedTable.parse(header + String(repeating: row, count: 100_000), as: .csv)
        #expect(whole.partial == nil)
        #expect(whole.rowCount == 100_000)
        let more = try await DelimitedTable.parse(header + String(repeating: row, count: 100_001), as: .csv)
        #expect(more.partial == .rows)
        #expect(more.rowCount == 100_000)
    }

    // Generated fixtures exercise different shapes without large checked-in blobs or timing flakes.
    @Test func nearLimitTallFileSortAndFind() async throws {
        let count = 75_000
        let payload = String(repeating: "x", count: 99)
        let source = "ID,Payload\n" + (1...count).reversed().map { "\($0),\(payload)\n" }.joined()
        #expect(source.utf8.count > 7 << 20)
        let table = try await DelimitedTable.parse(source, as: .csv)
        #expect(table.partial == nil)
        #expect(table.rowCount == count)
        let sorted = try await table.sorted(by: 0, direction: .ascending)
        #expect(sorted.first == count - 1)
        #expect(sorted.last == 0)
        let index = try await table.findIndex(order: sorted)
        #expect(index.pieces.count == 2 * (count + 1))
        #expect(index.cell(of: index.pieces.count - 1) == .init(position: count - 1, column: 1))
    }

    @Test func wideFileFindAndSourceMapping() async throws {
        let row = Array(repeating: "value", count: 511).joined(separator: "\t") + "\tlast\n"
        let table = try await DelimitedTable.parse(String(repeating: row, count: 951), as: .tsv)
        #expect(table.columnCount == 512)
        #expect(table.rowCount == 950)
        let index = try await table.findIndex(order: Array(table.fileOrder))
        let found = FileFind.search(index.pieces, query: "last", options: .init())
        #expect(found.matches.count == 951)
        #expect(found.matches.last.flatMap { index.cell(of: $0.piece)?.column } == 511)
        #expect(table.record(949).lines == 951...951)
    }

    @Test func cancelledCallerNeverReceivesAResult() async throws {
        let source = String(repeating: "a,b\n", count: 90_000)
        let table = try await DelimitedTable.parse(source, as: .csv)
        let parse = Task { try await DelimitedTable.parse(source, as: .csv) }
        let sort = Task { try await table.sorted(by: 0, direction: .ascending) }
        let find = Task { try await table.findIndex(order: Array(table.fileOrder)) }
        parse.cancel(); sort.cancel(); find.cancel()
        await #expect(throws: CancellationError.self) { try await parse.value }
        await #expect(throws: CancellationError.self) { try await sort.value }
        await #expect(throws: CancellationError.self) { try await find.value }
    }
}

@MainActor struct DelimitedTableModelTests {
    @Test func sortingMovesRowsButRevealsTheirSourceLines() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "Name,Units\nb,10\n\"a\nx\",2\nc,1\n", format: .csv, truncated: false))
        #expect(model.failure == nil)
        #expect(model.status == "3 rows")
        #expect(model.order == [0, 1, 2])
        let table = model.tableID
        let start = model.version

        await model.cycleSort(1)?.value
        #expect(model.sort == .init(column: 1, direction: .ascending))
        #expect(model.order == [2, 1, 0])
        #expect(model.positions(showing: 3...4) == [1])
        #expect(model.positions(showing: 1...2) == [2])
        #expect(model.findIndex?.pieces == ["Name", "Units", "c", "1", "a\nx", "2", "b", "10"])
        await model.cycleSort(1)?.value
        #expect(model.sort == .init(column: 1, direction: .descending))
        #expect(model.order == [0, 1, 2])
        #expect(model.positions == [0, 1, 2])
        await model.cycleSort(1)?.value
        #expect(model.sort == nil)
        #expect(model.order == [0, 1, 2])
        #expect(model.tableID == table)
        #expect(model.version == start + 3)
    }

    @Test func aChangedFileKeepsItsSortAndANewTableReplacesColumns() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "A,B\n2,y\n1,x\n", format: .csv, truncated: false))
        await model.cycleSort(1)?.value
        #expect(model.order == [1, 0])
        let table = model.tableID
        await model.load(.init(source: "A,B\n3,z\n1,x\n2,y\n", format: .csv, truncated: false))
        #expect(model.tableID == table + 1)
        #expect(model.sort == .init(column: 1, direction: .ascending))
        #expect(model.order == [1, 2, 0])

        await model.load(.init(source: "A\n1\n", format: .csv, truncated: false))
        #expect(model.sort == nil)
        #expect(model.order == [0])
    }

    @Test func frozenColumnsLeaveOneToScrollAndOutlastAChangedFile() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "A,B,C,D\n1,2,3,4\n", format: .csv, truncated: false))
        model.freezeColumns(9)
        #expect(model.frozenColumns == 3)
        model.freezeColumns(2)
        await model.load(.init(source: "A,B,C,D\n5,6,7,8\n", format: .csv, truncated: false))
        #expect(model.frozenColumns == 2)
        await model.load(.init(source: "A,B\n1,2\n", format: .csv, truncated: false))
        #expect(model.frozenColumns == 1)
        model.freezeColumns(0)
        #expect(model.frozenColumns == 0)
    }

    @Test func malformedFileReportsWhyAndShowsNoTable() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "A,B\n1,\"open\n", format: .csv, truncated: false))
        #expect(model.table == nil)
        #expect(model.failure == "Can’t preview CSV: unclosed quote at line 2.")
        #expect(model.failureLine == 2)
        #expect(model.status == nil)
        #expect(model.loading == false)

        await model.load(.init(source: "A\tB\n1\t2\n", format: .tsv, truncated: false))
        #expect(model.failure == nil)
        #expect(model.failureLine == nil)
        #expect(model.status == "1 row")
    }

    @Test func aCancelledLoadLeavesTheTableAndRetriesLater() async throws {
        let model = DelimitedTableModel()
        let input = DelimitedTableModel.Input(source: "A\n1\n", format: .csv, truncated: false)
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await model.load(input)
        }
        await cancelled.value
        #expect(model.table == nil)
        #expect(model.loading == false)
        await model.load(input)
        #expect(model.status == "1 row")
    }

    @Test func aSortStartedDuringAReloadSortsTheNewTable() async throws {
        let model = DelimitedTableModel()
        await model.load(.init(source: "A,B\n1,b\n2,a\n", format: .csv, truncated: false))
        let reload = Task { await model.load(.init(source: "A,B\n1,c\n2,a\n3,b\n", format: .csv, truncated: false)) }
        await Task.yield()
        let oldSort = model.cycleSort(1)
        await reload.value
        await oldSort?.value
        await model.sorting?.value
        #expect(model.status == "3 rows")
        #expect(model.sort == .init(column: 1, direction: .ascending))
        #expect(model.order == [1, 2, 0])
        #expect(model.positions == [2, 0, 1])
        #expect(model.findIndex?.pieces == ["A", "B", "2", "a", "3", "b", "1", "c"])
    }

    @Test func findIndexIgnoresPiecesItDoesNotHave() async throws {
        let empty = try await DelimitedTable.parse("", as: .csv).findIndex(order: [])
        #expect(empty.cell(of: 0) == nil)
        let index = try await DelimitedTable.parse("A\n1\n", as: .csv).findIndex(order: [0])
        #expect(index.cell(of: -1) == nil)
        #expect(index.cell(of: 2) == nil)
        #expect(index.cell(of: 1) == .init(position: 0, column: 0))
    }

    @Test func cellsShowOneBoundedLine() {
        let limit = DelimitedTableGridController.shownUnits
        #expect(DelimitedTableGridController.oneLine("a\r\nb\tc\nd") == "a ↵b c↵d")
        #expect(DelimitedTableGridController.oneLine("plain") == "plain")
        let long = String(repeating: "x", count: limit + 10)
        #expect(DelimitedTableGridController.oneLine(long) == String(repeating: "x", count: limit) + "…")
        #expect(DelimitedTableGridController.oneLine(String(repeating: "y", count: limit)) == String(repeating: "y", count: limit))
        let split = String(repeating: "z", count: limit - 1) + "😀"
        #expect(DelimitedTableGridController.oneLine(split) == String(repeating: "z", count: limit - 1) + "…")
    }

    @Test func formatsFollowFileTabPaths() {
        #expect(DelimitedTable.Format(pane: .file("data/orders.csv")) == .csv)
        #expect(DelimitedTable.Format(pane: .localFile("/tmp/export.tsv")) == .tsv)
        #expect(DelimitedTable.Format(pane: .file("notes.md")) == nil)
    }

    @Test func aTableHeadsAsOneFromItsFirstReadAndMalformedFilesHeadAsText() {
        typealias Format = DelimitedTable.Format
        // Loading: the header is already the table's, not a text file's path and Annotate.
        #expect(Format.headsTable(.csv, text: false, firstRead: true, failure: nil))
        #expect(Format.headsTable(.tsv, text: true, firstRead: false, failure: nil))
        // A malformed file falls back to text, with the text file's header.
        #expect(!Format.headsTable(.csv, text: true, firstRead: false, failure: "Line 3 has an unclosed quote."))
        // A load that failed shows its error under a text file's header.
        #expect(!Format.headsTable(.csv, text: false, firstRead: false, failure: nil))
        #expect(!Format.headsTable(nil, text: false, firstRead: true, failure: nil))
    }
}

struct DelimitedTableSelectionTests {
    private typealias Selection = DelimitedTableSelection
    private let size = DelimitedTableSelection.Size(rows: 10, columns: 3)

    @Test func commandClickPicksRowsAndARunBecomesARectangle() {
        let one = Selection.rows(2, 2, in: size)!
        let two = one.togglingRow(5, in: size)!
        #expect(two.rowSet == IndexSet([2, 5]))
        #expect(two.picked == IndexSet([2, 5]))
        #expect(two.isWholeRows(in: size))
        let run = two.togglingRow(3, in: size)!.togglingRow(4, in: size)!
        #expect(run.picked == nil)
        #expect(run.rows == 2...5)
        #expect(run.active.position == 5)
        #expect(Selection.rows(2, 2, in: size)!.togglingRow(2, in: size) == nil)
    }

    @Test func commandClickOnCellsStartsFromTheRowAlone() {
        let cells = Selection(anchor: .init(position: 1, column: 0), active: .init(position: 3, column: 1))
        #expect(cells.togglingRow(7, in: size)?.rowSet == IndexSet(integer: 7))
    }

    @Test func shiftClickAddsARunToPickedRows() {
        let picked = Selection.rows(1, 1, in: size)!.togglingRow(6, in: size)!
        let extended = picked.extendingRows(to: 8, in: size)!
        #expect(extended.rowSet == IndexSet([1, 6, 7, 8]))
        #expect(extended.extendingRows(to: 9, in: size)?.rowSet == IndexSet([1, 6, 7, 8, 9]))
        let plain = Selection.rows(4, 4, in: size)!.extendingRows(to: 2, in: size)!
        #expect(plain.rows == 2...4)
        #expect(plain.picked == nil)
    }

    @Test func arrowsLeavePickedRowsForOneCell() {
        let picked = Selection.rows(1, 1, in: size)!.togglingRow(6, in: size)!
        #expect(picked.moved(rows: 1, columns: 0, extending: false, in: size) == Selection(.init(position: 7, column: 2)))
        #expect(picked.clamped(to: .init(rows: 5, columns: 3)).rowSet == IndexSet(integer: 1))
    }
}

/// The Apple clients read each shared delimited table fixture exactly as the
/// terminal client's parser in `apps/cli/tui/delimited.ard` does. The
/// fixtures' `.json` records are written by that parser: from `apps/cli`,
/// `KIT_UPDATE_DELIMITED_FIXTURES=1 ard test test/delimited_test.ard`.
struct DelimitedTableFixtureTests {
    /// `testdata/delimited-tables` at the repository root, five levels above
    /// this file.
    static let directory = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
        url.deletingLastPathComponent()
    }.appendingPathComponent("testdata/delimited-tables")

    static var names: [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return files.filter { $0.hasSuffix(".csv") || $0.hasSuffix(".tsv") }.sorted()
    }

    struct Expected: Decodable, Equatable {
        struct Failure: Decodable, Equatable {
            var kind: String
            var line: Int
        }

        struct Record: Decodable, Equatable {
            var lines: [Int]
            var fields: [String]
        }

        var truncated: Bool
        var error: Failure?
        var columns: Int
        var partial: String
        var records: [Record]
    }

    @Test func fixturesArePresent() {
        #expect(Self.names.count >= 15)
    }

    @Test(arguments: names) func readsLikeTheReference(_ name: String) async throws {
        let source = try String(contentsOf: Self.directory.appendingPathComponent(name), encoding: .utf8)
        let json = Self.directory.appendingPathComponent((name as NSString).deletingPathExtension + ".json")
        let expected = try JSONDecoder().decode(Expected.self, from: Data(contentsOf: json))
        let format = DelimitedTable.Format(path: name)!
        var got = Expected(truncated: expected.truncated, error: nil, columns: 0, partial: "", records: [])
        do {
            let table = try await DelimitedTable.parse(source, as: format, truncated: expected.truncated)
            got.columns = table.columnCount
            got.partial = switch table.partial {
            case nil: ""
            case .bytes: "bytes"
            case .rows: "rows"
            case .columns: "columns"
            case .cells: "cells"
            case .fieldBytes: "field_bytes"
            }
            let records = (table.header.map { [$0] } ?? []) + table.fileOrder.map(table.record)
            got.records = records.map { record in
                .init(lines: [record.lines.lowerBound, record.lines.upperBound],
                      fields: (0..<record.fields.count).map { table.cell($0, in: record) })
            }
        } catch let error as DelimitedTable.ParseError {
            let kind = switch error {
            case .unclosedQuote: "unclosed_quote"
            case .unexpectedQuote: "unexpected_quote"
            case .afterQuote: "after_quote"
            case .bareCarriageReturn: "bare_carriage_return"
            }
            got.error = .init(kind: kind, line: error.line)
        }
        #expect(got == expected, "\(name)")
    }
}
