import KitClient
import SwiftUI

/// A file tab's header button that comments on the lines selected in its
/// source: up to 200, while the file as shown takes comments. It reads Use
/// selected range while a comment waits for new lines.
struct AnnotateSelectionButton: View {
    let annotations: AnnotationState
    /// The selected source lines, or nil when no one range is selected.
    let selectedLines: ClosedRange<Int>?
    /// Whether the file as shown takes comments now.
    let annotatable: Bool
    let begin: () -> Void

    var body: some View {
        Button(annotations.replacement == nil && annotations.selectionDraft == nil ? "Annotate selection" : "Use selected range") { begin() }
            .font(.kit(size: 11)).buttonStyle(.plain)
            .help("Annotate up to 200 selected lines")
            .disabled(selectedLines == nil || !annotatable || annotations.pending || annotations.editor != nil)
    }
}

/// What a file tab says above its lines about its comments: each comment
/// whose lines changed, a comment being written on lines that changed, and
/// how to choose new lines for one. `path` is the path the comments name: a
/// workspace path, or a host file's absolute path (ADR 0087).
struct FileAnnotationBanners: View {
    @Environment(\.mica) private var theme
    let annotations: AnnotationState
    let path: String
    /// The revision of the file as shown, or nil before it loads.
    let revision: String?
    /// The file shows as a table.
    let showsTable: Bool
    /// The file shows rendered, as a Markdown preview or a table.
    let rendered: Bool

    /// The file the comment being written is on, and the revision of its lines.
    private var editing: (path: String, revision: String)? {
        guard let anchor = annotations.editor?.anchor else { return nil }
        if let file = anchor.workspaceFile { return (file.path, file.fileRevision) }
        if let host = anchor.hostFile { return (host.path, host.fileRevision) }
        return nil
    }

    var body: some View {
        ForEach(annotations.records.filter { $0.path == path && $0.stale && !$0.isDiff }) { note in
            Button {
                annotations.inspected = note
            } label: {
                HStack {
                    Label { Text("File changed") } icon: { IconView(.warning, size: 12) }
                    Text(note.body).lineLimit(1)
                    Spacer()
                    Text("View captured source")
                }.font(.kit(size: 11)).foregroundStyle(theme.muted).padding(12).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        if let editing, editing.path == path, let revision, editing.revision != revision {
            HStack {
                Text("File changed. Your unsaved comment is preserved.")
                Spacer()
                Button("Select new range") { annotations.reselectEditor() }
                Button("Cancel") { annotations.cancelEditor() }
            }.font(.kit(size: 11)).foregroundStyle(theme.muted).padding(12)
        }
        if annotations.replacement?.path == path || annotations.selectionDraft?.path == path {
            HStack {
                Text((annotations.evidenceConflict == .staleFile ? "Refreshing the changed file. " : "") +
                    (showsTable ? "Select rows, then right-click to comment on them." :
                        rendered ? "Choose a block with + for your comment, or select lines in Source." :
                        "Select a new source range for your comment."))
                Spacer()
                Button("Cancel") { annotations.cancelEditor() }
            }.font(.kit(size: 11)).foregroundStyle(theme.muted).padding(12)
        }
    }
}
