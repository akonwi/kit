import Foundation

/// Immutable records in file order. Sort changes an index, not the records or their line anchors.
public struct DelimitedTable: Sendable {
    public enum Format: Sendable {
        case csv, tsv

        public init?(path: String) {
            switch (path as NSString).pathExtension.lowercased() {
            case "csv": self = .csv
            case "tsv": self = .tsv
            default: return nil
            }
        }

        public var separator: UInt8 { self == .csv ? 44 : 9 }
    }

    public struct Limits: Sendable {
        public var bytes: Int
        public var rows: Int // Data records; the header is separate.
        public var columns: Int
        // Stored fields, including the header; missing fields cost nothing. With
        // the byte and row caps, a full table measures about 50 MB at most.
        public var cells: Int
        public var fieldBytes: Int // Bound one noninterruptible decode or match.

        public init(bytes: Int = 8 << 20, rows: Int = 100_000, columns: Int = 512, cells: Int = 1_000_000,
                    fieldBytes: Int = 64 << 10) {
            self.bytes = bytes
            self.rows = rows
            self.columns = columns
            self.cells = cells
            self.fieldBytes = fieldBytes
        }
    }

    public enum Partial: Equatable, Sendable { case bytes, rows, columns, cells, fieldBytes }
    public enum ParseError: Error, Equatable, Sendable {
        case unclosedQuote(line: Int), unexpectedQuote(line: Int), afterQuote(line: Int), bareCarriageReturn(line: Int)

        /// The line, counted from 1, where the file stops parsing.
        public var line: Int {
            switch self {
            case .unclosedQuote(let line), .unexpectedQuote(let line), .afterQuote(let line), .bareCarriageReturn(let line): line
            }
        }
    }

    public struct Record: Sendable {
        public let fields: Range<Int>
        public let lines: ClosedRange<Int>
    }

    public enum Direction: Sendable { case ascending, descending }

    private let fields: [String]
    private let records: [Record] // Header followed by data records.
    public let columnCount: Int
    public let partial: Partial?

    public var rowCount: Int { max(0, records.count - 1) }
    public var header: Record? { records.first }
    public var fileOrder: Range<Int> { 0..<rowCount }

    /// Call only with a row in `fileOrder`.
    public func record(_ row: Int) -> Record { records[row + 1] }
    public func cell(_ column: Int, in record: Record) -> String {
        (0..<record.fields.count).contains(column) ? fields[record.fields.lowerBound + column] : ""
    }

    /// Records overlapping a source range, as zero-based indices including header.
    public func records(intersecting lines: ClosedRange<Int>) -> Range<Int> {
        func lowerBound(where passes: (Record) -> Bool) -> Int {
            var low = 0, high = records.count
            while low < high {
                let middle = (low + high) / 2
                if passes(records[middle]) { high = middle } else { low = middle + 1 }
            }
            return low
        }
        return lowerBound { $0.lines.upperBound >= lines.lowerBound } ..< lowerBound { $0.lines.lowerBound > lines.upperBound }
    }

    /// The row numbers shown beside the records on a source range, counted
    /// from 1 after the header. Nil when the range touches the header.
    public func rowNumbers(on lines: ClosedRange<Int>) -> ClosedRange<Int>? {
        let records = records(intersecting: lines)
        guard let first = records.first, let last = records.last, first > 0 else { return nil }
        return first...last
    }

    /// The download can already be truncated at a physical line boundary, which
    /// need not be a complete quoted record. Only publish complete records.
    public static func parse(_ source: String, as format: Format, truncated: Bool = false,
                      limits: Limits = Limits()) async throws -> Self {
        try await worker {
            let bytes = Array(source.utf8.prefix(limits.bytes + 1))
            let cut = truncated || bytes.count > limits.bytes
            var parser = Parser(bytes: bytes, end: min(limits.bytes, bytes.count), separator: format.separator,
                                cut: cut, limits: limits)
            return try parser.parse()
        }
    }

    /// Numeric only when all nonblank fields are finite numbers. Blank fields
    /// sort last in both directions, then file order breaks equal-value ties.
    public func sorted(by column: Int, direction: Direction) async throws -> [Int] {
        try await Self.worker { try sortedOrder(by: column, direction: direction) }
    }

    private func sortedOrder(by column: Int, direction: Direction) throws -> [Int] {
        guard (0..<columnCount).contains(column) else { return Array(fileOrder) }
        let keys = try fileOrder.map { row in
            if row & 511 == 0 { try Task.checkCancellation() }
            let text = cell(column, in: record(row))
            return (text: text, integer: Int64(text), number: Double(text).flatMap { $0.isFinite ? $0 : nil })
        }
        let integral = keys.allSatisfy { $0.text.isEmpty || $0.integer != nil }
        let numeric = !integral && keys.allSatisfy { $0.text.isEmpty || $0.number != nil }
        var comparisons = 0
        return try fileOrder.sorted { a, b in
            comparisons += 1
            if comparisons & 511 == 0 { try Task.checkCancellation() }
            let lhs = keys[a], rhs = keys[b]
            if lhs.text.isEmpty != rhs.text.isEmpty { return !lhs.text.isEmpty }
            if integral, let l = lhs.integer, let r = rhs.integer, l != r { return direction == .ascending ? l < r : l > r }
            if numeric, let l = lhs.number, let r = rhs.number, l != r { return direction == .ascending ? l < r : l > r }
            if !integral, !numeric, lhs.text != rhs.text {
                return direction == .ascending ? lhs.text < rhs.text : lhs.text > rhs.text
            }
            return a < b
        }
    }

    /// The text Find searches, one piece per cell: the header's, then each
    /// row's in display order. `starts[position + 1]` is the first piece of
    /// display position `position`; the header's position is -1. Pieces share
    /// the table's strings, so this costs an array of references, not a copy.
    public struct FindIndex: Sendable {
        public let pieces: [String]
        public let starts: [Int]

        public struct Cell: Equatable, Sendable {
            public let position: Int // -1 is the header.
            public let column: Int

            public init(position: Int, column: Int) {
                self.position = position
                self.column = column
            }
        }

        /// The display position and column of a piece; nil for one this index doesn't have.
        public func cell(of piece: Int) -> Cell? {
            guard pieces.indices.contains(piece), !starts.isEmpty else { return nil }
            var low = 0, high = starts.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if starts[middle] <= piece { low = middle } else { high = middle - 1 }
            }
            return Cell(position: low - 1, column: piece - starts[low])
        }

        public func piece(position: Int, column: Int) -> Int? {
            guard starts.indices.contains(position + 1) else { return nil }
            let piece = starts[position + 1] + column
            let end = position + 2 < starts.count ? starts[position + 2] : pieces.count
            return piece < end ? piece : nil
        }
    }

    /// The rows in display order, each row's display position, and what
    /// Find searches in that order: all built off the caller's actor.
    public struct Arrangement: Sendable {
        public let order: [Int]
        public let positions: [Int]
        public let index: FindIndex
    }

    /// Arranges rows by `column` in `direction`, or in file order for nil.
    public func arrangement(by column: Int?, direction: Direction = .ascending) async throws -> Arrangement {
        try await Self.worker {
            let order = try column.map { try sortedOrder(by: $0, direction: direction) } ?? Array(fileOrder)
            var positions = Array(repeating: 0, count: rowCount)
            for (position, row) in order.enumerated() where positions.indices.contains(row) { positions[row] = position }
            return Arrangement(order: order, positions: positions, index: try makeFindIndex(order: order))
        }
    }

    public func findIndex(order: [Int]) async throws -> FindIndex {
        try await Self.worker { try makeFindIndex(order: order) }
    }

    private func makeFindIndex(order: [Int]) throws -> FindIndex {
        var pieces: [String] = []
        pieces.reserveCapacity(fields.count)
        var starts: [Int] = []
        starts.reserveCapacity(order.count + 1)
        if let header {
            starts.append(0)
            pieces.append(contentsOf: fields[header.fields])
        }
        for (position, row) in order.enumerated() {
            if position & 1023 == 0 { try Task.checkCancellation() }
            starts.append(pieces.count)
            guard fileOrder.contains(row) else { continue }
            pieces.append(contentsOf: fields[record(row).fields])
        }
        return FindIndex(pieces: pieces, starts: starts)
    }

    /// Display hints from the header and the first rows: each column's widest
    /// value in characters, capped, and whether its values all read as numbers.
    public struct ColumnHint: Equatable, Sendable {
        public var characters: Int
        public var numeric: Bool

        public init(characters: Int, numeric: Bool) {
            self.characters = characters
            self.numeric = numeric
        }
    }

    public static let sampleRows = 200

    public func columnHints() async throws -> [ColumnHint] {
        try await Self.worker {
            var hints = Array(repeating: ColumnHint(characters: 0, numeric: true), count: columnCount)
            var seen = Array(repeating: false, count: columnCount)
            if let header {
                for column in 0..<columnCount { hints[column].characters = min(cell(column, in: header).count, 48) }
            }
            for row in 0..<min(rowCount, Self.sampleRows) {
                try Task.checkCancellation()
                let record = record(row)
                for column in 0..<min(columnCount, record.fields.count) {
                    let text = cell(column, in: record)
                    guard !text.isEmpty else { continue }
                    hints[column].characters = max(hints[column].characters, min(text.count, 48))
                    seen[column] = true
                    if hints[column].numeric, Double(text) == nil { hints[column].numeric = false }
                }
            }
            for column in 0..<columnCount where !seen[column] { hints[column].numeric = false }
            return hints
        }
    }

    public func copyRow(_ row: Int) async throws -> String {
        try await copyBlock(rows: [row], columns: 0...max(0, columnCount - 1))
    }

    /// The rows at `positions` of a display `order`, by `columns`, as TSV;
    /// the positions are looked up off the caller's actor.
    public func copyBlock(order: [Int], positions: IndexSet, columns: ClosedRange<Int>) async throws -> String {
        try await copyBlock(rows: DisplayRows(order: order, positions: positions), columns: columns)
    }

    /// File-order rows at display positions, in display order.
    private struct DisplayRows: Collection, Sendable {
        let order: [Int]
        let positions: IndexSet
        var startIndex: IndexSet.Index { positions.startIndex }
        var endIndex: IndexSet.Index { positions.endIndex }
        func index(after index: IndexSet.Index) -> IndexSet.Index { positions.index(after: index) }
        subscript(index: IndexSet.Index) -> Int {
            let position = positions[index]
            return order.indices.contains(position) ? order[position] : -1
        }
    }

    /// `rows` (file order, in the order given) by `columns`, as TSV: one line
    /// per row, a value with a tab, line break or quote quoted.
    public func copyBlock<Rows: Collection<Int> & Sendable>(rows: Rows, columns: ClosedRange<Int>) async throws -> String {
        try await Self.worker {
            guard columnCount > 0 else { return "" }
            let columns = max(0, columns.lowerBound)...min(columnCount - 1, columns.upperBound)
            var lines: [String] = []
            lines.reserveCapacity(rows.count)
            for (index, row) in rows.enumerated() where fileOrder.contains(row) {
                if index & 255 == 0 { try Task.checkCancellation() }
                let record = record(row)
                lines.append(columns.map { column in
                    let value = cell(column, in: record)
                    guard value.utf8.contains(where: { $0 == 9 || $0 == 10 || $0 == 13 || $0 == 34 }) else { return value }
                    return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }.joined(separator: "\t"))
            }
            return lines.joined(separator: "\n")
        }
    }

    /// A value as one line of at most `limit` UTF-16 units, as a grid cell
    /// shows it: each line break becomes one ↵ and a tab a space, so find
    /// ranges still line up, and a cut value ends in …
    public static func oneLine(_ value: String, limit: Int) -> String {
        // One unit past the limit says whether there's more, without counting the rest.
        var units = Array(value.utf16.prefix(limit + 1))
        let cut = units.count > limit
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

    private static func worker<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let job = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            let value = try await job.value
            try Task.checkCancellation()
            return value
        } onCancel: { job.cancel() }
    }

    private struct Parser {
        enum State { case start, plain, quoted, closed }

        let bytes: [UInt8]
        let end: Int
        let separator: UInt8
        let cut: Bool
        let limits: Limits
        var index = 0, fieldStart = 0, line = 1, recordLine = 1, quoteLine = 1
        var state = State.start
        var escaped = false
        var fields: [String] = []
        var records: [Record] = []
        var recordStart = 0, columnCount = 0
        var partial: Partial?

        mutating func parse() throws -> DelimitedTable {
            if end >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { index = 3 }
            fieldStart = index
            var recordByte = index
            var nextCheck = index
            while index < end {
                if index >= nextCheck { try Task.checkCancellation(); nextCheck = index + 4096 }
                if records.count > limits.rows { partial = .rows; break }
                // A field that runs past the budget stops the preview at the last whole record.
                if index - fieldStart > limits.fieldBytes { partial = .fieldBytes; break }
                let byte = bytes[index]
                let crlf = byte == 13 && index + 1 < end && bytes[index + 1] == 10
                let newline = byte == 10 || crlf
                if state == .quoted {
                    if byte == 34 {
                        if index + 1 < end, bytes[index + 1] == 34 {
                            index += 2; escaped = true; continue
                        }
                        state = .closed
                    } else if newline {
                        line += 1
                        if crlf { index += 1 }
                    }
                } else if byte == separator || newline {
                    guard finishField() else { break }
                    if newline {
                        finishRecord()
                        line += 1
                        recordLine = line
                        if crlf { index += 1 }
                        recordByte = index + 1
                    } else if fields.count - recordStart >= limits.columns {
                        partial = .columns; break
                    }
                    fieldStart = index + 1
                    state = .start
                } else if byte == 13 {
                    // A CR at a clipped boundary may be the start of CRLF.
                    if cut && index + 1 == end { break }
                    throw ParseError.bareCarriageReturn(line: line)
                } else if state == .closed {
                    throw ParseError.afterQuote(line: line)
                } else if byte == 34 {
                    guard state == .start else { throw ParseError.unexpectedQuote(line: line) }
                    quoteLine = line
                    state = .quoted
                } else {
                    state = .plain
                }
                index += 1
            }
            if partial == nil {
                if cut { partial = .bytes }
                else if recordByte < end {
                    if state == .quoted { throw ParseError.unclosedQuote(line: quoteLine) }
                    if finishField() { finishRecord() }
                }
            }
            fields.removeSubrange(recordStart..<fields.count)
            return DelimitedTable(fields: fields, records: records, columnCount: columnCount, partial: partial)
        }

        mutating func finishField() -> Bool {
            guard index - fieldStart <= limits.fieldBytes else { partial = .fieldBytes; return false }
            guard fields.count < limits.cells else { partial = .cells; return false }
            guard fields.count - recordStart < limits.columns else { partial = .columns; return false }
            let range = state == .closed ? (fieldStart + 1)..<(index - 1) : fieldStart..<index
            let text = String(decoding: bytes[range], as: UTF8.self)
            fields.append(escaped ? text.replacingOccurrences(of: "\"\"", with: "\"") : text)
            escaped = false
            return true
        }

        mutating func finishRecord() {
            let range = recordStart..<fields.count
            records.append(Record(fields: range, lines: recordLine...line))
            columnCount = max(columnCount, range.count)
            recordStart = fields.count
        }
    }
}
