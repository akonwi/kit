import KitClient
import SwiftUI

/// A CSV or TSV file tab's body while its file reads as a table: the grid,
/// why it stops short when it does, and the comments on the selected row or
/// the one being written. The pane shows the file's text instead when the
/// model reports a failure.
struct DelimitedTablePreview: View {
    @Environment(\.mica) private var theme
    let model: DelimitedTableModel
    let find: FileFind?
    let lineReveal: FileLineReveal?
    let lineRevealed: (FileLineReveal) -> Void
    var annotations: MarkdownPreviewAnnotations? = nil
    /// The display positions of the rows selected in the grid.
    @State private var selectedRows: IndexSet?

    var body: some View {
        VStack(spacing: 0) {
            if let note = model.partialNote {
                Text(note).font(.kit(size: 12)).foregroundStyle(theme.warning)
                    .padding(.horizontal, 20).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                Rule()
            }
            if let table = model.table {
                DelimitedTableGrid(model: model, version: model.version, tableID: model.tableID, theme: theme, find: find,
                                   findState: findState, reveal: reveal, revealed: revealed, notes: notedLines,
                                   comment: comment, selectionChanged: { selectedRows = $0 })
                    .overlay {
                        if table.rowCount == 0 { Text("No rows").font(.kit(size: 12)).foregroundStyle(theme.muted) }
                    }
            } else {
                Text("Reading rows…").font(.kit(size: 12)).foregroundStyle(theme.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            commentArea
        }
    }

    // MARK: Find and reveals

    private var findState: DelimitedTableFindState {
        guard let find else { return .init() }
        return .init(open: find.isOpen, searches: find.searches, reveal: find.revealRequest,
                     dismiss: find.dismissRequest, current: find.current)
    }

    /// A followed link's lines, or else the revealed comment's.
    private var reveal: DelimitedTableReveal? {
        if let lineReveal { return .init(id: lineReveal.id, lines: lineReveal.lines.start...lineReveal.lines.end) }
        guard let annotations, let id = annotations.state.revealed,
              let note = annotations.notes.first(where: { $0.id == id }),
              let range = annotations.document.range(note.anchor) else { return nil }
        return .init(id: annotations.state.revealToken, lines: (range.lowerBound + 1)...(range.upperBound + 1))
    }

    private func revealed(_ id: UUID) {
        if let lineReveal, lineReveal.id == id { lineRevealed(lineReveal) }
        else if let annotations, annotations.state.revealToken == id { annotations.state.revealed = nil }
    }

    // MARK: Comments

    private var notedLines: [ClosedRange<Int>] {
        guard let annotations else { return [] }
        return annotations.notes.compactMap { note in
            annotations.document.range(note.anchor).map { ($0.lowerBound + 1)...($0.upperBound + 1) }
        }
    }

    private var comment: ((ClosedRange<Int>) -> Void)? {
        guard let annotations, annotations.canAnnotate else { return nil }
        return { annotations.begin($0) }
    }

    /// The comments on the selected rows' lines.
    private var selectedNotes: [FileAnnotation] {
        guard let annotations, let rows = selectedRows else { return [] }
        return annotations.notes.filter { note in
            guard let range = annotations.document.range(note.anchor) else { return false }
            return model.positions(showing: (range.lowerBound + 1)...(range.upperBound + 1)).contains(where: rows.contains)
        }
    }

    private var editing: Bool {
        guard let annotations, let anchor = annotations.state.editor?.anchor else { return false }
        return annotations.document.range(anchor) != nil
    }

    @ViewBuilder private var commentArea: some View {
        if let annotations, editing {
            Rule()
            AnnotationInput(annotations: annotations.state, client: annotations.client, session: annotations.session,
                            cancel: { annotations.state.cancelEditor() })
                .font(.kit(size: 13)).padding(12)
        } else if let annotations, !selectedNotes.isEmpty {
            Rule()
            VStack(alignment: .leading, spacing: 8) {
                ForEach(selectedNotes) { note in
                    AnnotationNote(annotation: note, edit: { annotations.edit(note) }, delete: { annotations.delete(note) })
                }
            }
            .font(.kit(size: 13)).padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
