import Foundation
import KitClient
import Observation

/// A CSV or TSV file tab's table: the parsed file, the order its rows show
/// in, and what Find searches. Parsing, sorting and indexing run off the main
/// actor; a newer request cancels an older one, whose result is dropped.
@MainActor @Observable final class DelimitedTableModel {
    struct Sort: Equatable {
        var column: Int
        var direction: DelimitedTable.Direction
    }

    /// What a load parses. Equal inputs don't parse again.
    struct Input: Equatable {
        var source: String
        var format: DelimitedTable.Format
        var truncated: Bool
    }

    private(set) var table: DelimitedTable?
    private(set) var hints: [DelimitedTable.ColumnHint] = []
    /// Why the file doesn't show as a table, which then shows its text.
    private(set) var failure: String?
    private(set) var sort: Sort?
    /// Display position to file-order row.
    private(set) var order: [Int] = []
    /// File-order row to display position.
    private(set) var positions: [Int] = []
    private(set) var findIndex: DelimitedTable.FindIndex?
    /// Changes whenever the table, its order, or its find index changes.
    private(set) var version = 0
    /// Changes when a new table replaces the last, whose columns no longer apply.
    private(set) var tableID = 0
    private(set) var loading = false
    /// How many columns, from the first, stay in view as the grid scrolls
    /// sideways; 0 for none. At least one column always scrolls.
    private(set) var frozenColumns = 0

    @ObservationIgnored private var input: Input?
    /// The sort in progress, if any.
    @ObservationIgnored private(set) var sorting: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    nonisolated init() {}

    /// The pane header's row count, once the file parses.
    var status: String? {
        guard let table else { return nil }
        return DelimitedTableModel.count(table.rowCount, "row")
    }

    /// Why the table stops before the file's end, when the download itself
    /// reached the end. A truncated download already says so in the footer.
    var partialNote: String? {
        guard let table, let partial = table.partial else { return nil }
        let shown = "Showing the first " + DelimitedTableModel.count(table.rowCount, "row")
        switch partial {
        case .bytes: return input?.truncated == true ? nil : shown
        case .rows, .cells: return shown
        case .columns: return shown + "; the next is too wide to preview"
        case .fieldBytes: return shown + "; the next has a value too long to preview"
        }
    }

    /// Parses `input` unless it's what shows. A file that changes keeps its
    /// sort; the old table shows until the new one is ready.
    func load(_ input: Input) async {
        guard input != self.input else { return }
        self.input = input
        generation += 1
        let generation = generation
        sorting?.cancel()
        loading = true
        defer { if generation == self.generation { loading = false } }
        do {
            let table = try await DelimitedTable.parse(input.source, as: input.format, truncated: input.truncated)
            let hints = try await table.columnHints()
            let sort = self.sort.flatMap { $0.column < table.columnCount ? $0 : nil }
            let arrangement = try await table.arrangement(by: sort?.column, direction: sort?.direction ?? .ascending)
            guard generation == self.generation else { return }
            // A sort begun on the old table mustn't land on this one, but a
            // header clicked meanwhile still sorts the new one.
            sorting?.cancel()
            sorting = nil
            let wanted = self.sort.flatMap { $0.column < table.columnCount ? $0 : nil }
            let old = self.table
            self.table = table
            tableID += 1
            self.hints = hints
            self.sort = sort
            frozenColumns = min(frozenColumns, max(0, table.columnCount - 1))
            failure = nil
            apply(arrangement)
            Self.release(old)
            if wanted != sort { arrange(wanted) }
        } catch let error as DelimitedTable.ParseError {
            guard generation == self.generation else { return }
            sorting?.cancel()
            sorting = nil
            let old = (table, order, positions, findIndex)
            table = nil; hints = []; order = []; positions = []; findIndex = nil
            Self.release(old)
            tableID += 1
            failure = Self.message(error, format: input.format)
            version += 1
        } catch {
            // Cancelled: a newer load or the view going away owns the state.
            if generation == self.generation { self.input = nil }
        }
    }

    /// Keeps the first `count` columns in view as the grid scrolls sideways.
    func freezeColumns(_ count: Int) {
        frozenColumns = max(0, min(count, (table?.columnCount ?? 0) - 1))
    }

    /// Sorts by `column` ascending, then descending, then back to file order.
    @discardableResult func cycleSort(_ column: Int) -> Task<Void, Never>? {
        guard let table, (0..<table.columnCount).contains(column) else { return nil }
        let next: Sort? = switch sort {
        case let sort? where sort.column == column && sort.direction == .ascending: Sort(column: column, direction: .descending)
        case let sort? where sort.column == column: nil
        default: Sort(column: column, direction: .ascending)
        }
        return arrange(next)
    }

    @discardableResult private func arrange(_ next: Sort?) -> Task<Void, Never>? {
        guard let table else { return nil }
        sort = next
        sorting?.cancel()
        let tableID = tableID
        sorting = Task { [weak self] in
            do {
                let arrangement = try await table.arrangement(by: next?.column, direction: next?.direction ?? .ascending)
                guard let self, tableID == self.tableID, self.sort == next else { return }
                self.apply(arrangement)
            } catch {}
        }
        return sorting
    }

    /// The file-order row at a display position.
    func row(at position: Int) -> Int? { order.indices.contains(position) ? order[position] : nil }

    /// The display position of a file-order row.
    func position(of row: Int) -> Int? { positions.indices.contains(row) ? positions[row] : nil }

    /// The display positions showing records that `lines` (1-based) touch, in display order.
    func positions(showing lines: ClosedRange<Int>) -> [Int] {
        guard let table else { return [] }
        // Record indices include the header at 0.
        return table.records(intersecting: lines).compactMap { $0 == 0 ? nil : position(of: $0 - 1) }.sorted()
    }

    /// Shows an arrangement built off the main actor: assignments only.
    private func apply(_ arrangement: DelimitedTable.Arrangement) {
        let old = (order, positions, findIndex)
        order = arrangement.order
        positions = arrangement.positions
        findIndex = arrangement.index
        version += 1
        Self.release(old)
    }

    /// Frees replaced storage, up to a table's worth of strings, off the
    /// main actor. Call after the model has dropped its own references.
    private nonisolated static func release(_ old: some Sendable) {
        Task.detached(priority: .background) { withExtendedLifetime(old) {} }
    }

    static func message(_ error: DelimitedTable.ParseError, format: DelimitedTable.Format) -> String {
        let name = format == .csv ? "CSV" : "TSV"
        let reason = switch error {
        case .unclosedQuote(let line): "unclosed quote at line \(line)"
        case .unexpectedQuote(let line): "unexpected quote at line \(line)"
        case .afterQuote(let line): "text after a closing quote at line \(line)"
        case .bareCarriageReturn(let line): "carriage return without a line feed at line \(line)"
        }
        return "Can’t preview \(name): \(reason)."
    }

    static func count(_ value: Int, _ noun: String) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.groupingSeparator = ","
        formatter.usesGroupingSeparator = true
        return (formatter.string(from: NSNumber(value: value)) ?? String(value)) + " " + noun + (value == 1 ? "" : "s")
    }
}

extension DelimitedTable.Format {
    /// The table format a file tab's path names, or nil for other files.
    init?(pane: WorkspacePane) {
        switch pane {
        case .file(let path), .hostFile(let path), .localFile(let path): self.init(path: path)
        default: return nil
        }
    }

    /// Whether a file tab's header is a table's rather than a text file's.
    /// A CSV or TSV heads as a table from its first read, so the header
    /// doesn't change once the rows arrive; one that won't parse, or that
    /// fails to load, heads as the text it falls back to.
    static func headsTable(_ format: Self?, text: Bool, firstRead: Bool, failure: String?) -> Bool {
        guard format != nil, failure == nil else { return false }
        return text || firstRead
    }
}
