import KitClient
import KitDictation
import SwiftUI

/// How a diff's rows become a comment's range. A comment covers lines on
/// one side: removed lines are the old file's, the rest are the new file's.
enum DiffComments {
    /// The side a selection starting on `row` covers.
    static func side(_ row: DiffDisplayRow) -> String {
        row.kind == "deletion" ? "old" : "new"
    }

    /// Whether a row can start a comment: it has a line number.
    static func selectable(_ row: DiffDisplayRow) -> Bool {
        row.number(side(row)) != nil
    }

    /// The anchor for the rows from `start` toward `target`, stopping at
    /// the last row the range can reach: the same side, one hunk, and up to
    /// 200 lines. Removed lines only reach other removed lines. Nil when not even `start` can take a comment.
    static func extend(_ document: DiffDocument, from start: Int, toward target: Int, side: String)
        -> WireAnnotationAnchor? {
        guard document.rows.indices.contains(start) else { return nil }
        var best = document.anchor(rows: start...start, side: side)
        guard best != nil else { return nil }
        let step = target >= start ? 1 : -1
        var index = start
        while index != target {
            index += step
            guard document.rows.indices.contains(index) else { break }
            // The gutter shows old numbers only on removed lines, so those
            // are all a selection of old lines covers.
            if side == "old" && !["deletion", "marker"].contains(document.rows[index].kind) { break }
            guard let anchor = document.anchor(rows: min(start, index)...max(start, index), side: side) else {
                // Lines from the other side pass under it; a gap or the limit ends it.
                let row = document.rows[index]
                if row.kind != "hunk" && row.number(side) == nil { continue }
                break
            }
            best = anchor
        }
        return best
    }

    /// The rows a comment covers. A comment written before the diff's
    /// revision moved still finds its rows while its file is unchanged.
    static func rows(_ document: DiffDocument, _ anchor: WireAnnotationAnchor) -> ClosedRange<Int>? {
        if let rows = document.range(anchor) { return rows }
        guard anchor.workingTreeDiff?.fileRevision == document.file.fileRevision else { return nil }
        return nearby(document, anchor)
    }

    /// Whether a comment was written on this file of this comparison.
    static func belongs(_ note: FileAnnotation, to document: DiffDocument) -> Bool {
        note.diffAnchor?.path == document.file.path && note.diffAnchor?.targetId == document.observation.target.id
    }

    /// The rows that now carry a comment's line numbers, whatever changed
    /// under it: where a comment whose code changed is shown.
    static func nearby(_ document: DiffDocument, _ anchor: WireAnnotationAnchor) -> ClosedRange<Int>? {
        guard let diff = anchor.workingTreeDiff, diff.path == document.file.path,
              diff.targetId == document.observation.target.id else { return nil }
        let lines = diff.startLine...diff.endLine
        let indices = document.rows.indices.filter { document.rows[$0].number(diff.side).map(lines.contains) ?? false }
        guard let first = indices.first, let last = indices.last else { return nil }
        return first...last
    }

    /// The runs of rows between the places something sits under a row.
    static func segments(count: Int, after breaks: Set<Int>) -> [Range<Int>] {
        var segments: [Range<Int>] = [], start = 0
        for end in breaks.sorted() where end >= start && end < count {
            segments.append(start..<(end + 1))
            start = end + 1
        }
        if start < count || segments.isEmpty { segments.append(start..<count) }
        return segments
    }

    /// A saved comment's card, to scroll to.
    static func cardID(_ id: UInt64) -> String { "comment-\(id)" }

    /// The line a saved comment's card leads with.
    static func caption(_ note: FileAnnotation) -> String {
        let lines = note.startLine == note.endLine ? "line \(note.startLine)" : "lines \(note.rangeLabel)"
        let removed = note.diffAnchor?.side == "old" ? "Removed " + lines : lines.prefix(1).uppercased() + lines.dropFirst()
        return removed + " · goes with your next message"
    }

    /// The composer's placeholder: `Comment on lines 1671–1673`. `named`
    /// says which file, for a screen that shows another. `rows` are the
    /// numbers a table shows beside the lines: `Comment on rows 4–6`.
    static func prompt(_ anchor: WireAnnotationAnchor, named: Bool = false, rows: ClosedRange<Int>? = nil) -> String {
        let path: String, lines: ClosedRange<Int>
        if let file = anchor.workspaceFile {
            (path, lines) = (file.path, file.startLine...file.endLine)
        } else if let host = anchor.hostFile {
            (path, lines) = (host.path, host.startLine...host.endLine)
        } else if let diff = anchor.workingTreeDiff {
            (path, lines) = (diff.path, diff.startLine...diff.endLine)
        } else {
            return "Comment"
        }
        let unit = rows == nil ? "line" : "row", numbers = rows ?? lines
        let file = named ? ChangesFormat.split(path).name + " " : ""
        let removed = anchor.workingTreeDiff?.side == "old" ? "removed " : ""
        let range = numbers.count == 1 ? "\(unit) \(numbers.lowerBound)"
            : "\(unit)s \(numbers.lowerBound)–\(numbers.upperBound)"
        return "Comment on \(file)\(removed)\(range)"
    }

    /// The anchor on the diff as it is now, while its file is unchanged.
    static func current(_ anchor: WireAnnotationAnchor, in document: DiffDocument?) -> WireAnnotationAnchor {
        guard let document, let side = anchor.workingTreeDiff?.side, let rows = rows(document, anchor) else { return anchor }
        return document.anchor(rows: rows, side: side) ?? anchor
    }

    /// The end of the lines being commented on, to scroll to.
    static let selectionID = "comment-selection"
}

/// The composer while a comment on lines is written, in a diff or a file.
/// Sending saves it to the session, to go with the next message.
struct LineCommentComposer: View {
    @Bindable var annotations: AnnotationState
    let editor: AnnotationState.Editor
    /// Whether the screen shows the lines; if not, the file is named.
    let shown: Bool
    /// The row numbers of the lines, when a table shows them.
    var rows: ClosedRange<Int>?
    let save: () -> Void

    var body: some View {
        CommentComposer(prompt: DiffComments.prompt(editor.anchor, named: !shown, rows: rows), text: $annotations.draft,
                        error: annotations.error, dismissError: annotations.acknowledgeUncertainty,
                        // After an unclear answer, the error is read before another try.
                        canSave: FileAnnotation.validBody(annotations.draft) && !annotations.uncertain,
                        pending: annotations.pending, saveLabel: editor.editing == nil ? "Comment" : "Save",
                        identifier: "diff-comment", cancel: annotations.cancelEditor, save: save)
    }
}

/// The comment Changes is bringing into view, and what its card calls once
/// it's shown so Changes can scroll to it.
struct CommentReveal {
    var id: UInt64?
    var shown: (UInt64) -> Void = { _ in }
}

extension EnvironmentValues {
    @Entry var commentReveal = CommentReveal()
}

/// A saved comment under its lines, in a diff or a file, waiting to go
/// with the next message. Its menu edits it in the box or deletes it.
struct DiffCommentCard: View {
    let note: FileAnnotation
    let enabled: Bool
    /// Whether a tap on a line number places this comment.
    var placing = false
    let edit: () -> Void
    let delete: () -> Void
    var selectNewRange: () -> Void = {}
    var stopPlacing: () -> Void = {}
    @Environment(\.commentReveal) private var reveal

    var body: some View {
        Group {
            if note.stale {
                changed
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("\(changedLabel), \(note.body)")
            } else {
                saved.accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
        .overlay { RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.border, lineWidth: 0.5) }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityIdentifier("diff-comment-card")
        .id(DiffComments.cardID(note.id))
        .onChange(of: reveal.id == note.id, initial: true) { _, revealed in
            if revealed { reveal.shown(note.id) }
        }
    }

    /// `Diff changed` or `File changed`.
    private var changedLabel: String { note.isDiff ? "Diff changed" : "File changed" }

    /// The code under it changed: say so, and offer to move or delete it.
    private var changed: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(changedLabel, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.warning)
            Text(note.body)
                .font(.system(size: 16))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if placing {
                HStack(spacing: 12) {
                    Text("Tap a line number to place it.")
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.muted)
                    Spacer(minLength: 0)
                    Button("Cancel", action: stopPlacing)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .accessibilityIdentifier("diff-comment-stop-placing")
                }
            } else {
                HStack(spacing: 20) {
                    Button("Select new range", action: selectNewRange)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 36)
                        .overlay { Capsule().strokeBorder(Theme.strongBorder, lineWidth: 1) }
                        .accessibilityIdentifier("diff-comment-select-range")
                    Button("Delete", role: .destructive, action: delete)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.danger)
                        .accessibilityIdentifier("diff-comment-delete")
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
            }
        }
    }

    private var saved: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.accent)
                Text(DiffComments.caption(note))
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Menu {
                    Button("Edit", systemImage: "pencil", action: edit)
                    Button("Delete", systemImage: "trash", role: .destructive, action: delete)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 32, height: 24)
                        .contentShape(Rectangle())
                }
                .disabled(!enabled)
                .accessibilityLabel("Comment options")
                .accessibilityIdentifier("diff-comment-menu")
            }
            Text(note.body)
                .font(.system(size: 16))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
