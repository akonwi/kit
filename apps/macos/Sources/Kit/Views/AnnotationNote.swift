import SwiftUI

/// A saved comment under the lines it covers: interface text on a raised
/// card, with Edit and Delete appearing while the pointer is over it.
struct AnnotationNote: View {
    @Environment(\.mica) private var theme
    let annotation: FileAnnotation
    var edit: () -> Void = {}
    var delete: () -> Void = {}
    /// The session's server can't take changes now, so the note offers none.
    @Environment(\.sessionReadOnly) private var readOnly
    @State private var hovered = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if annotation.stale {
                Label("File changed", icon: .warning)
                    .font(.kit(size: 11)).foregroundStyle(theme.muted)
            }
            HStack(alignment: .top, spacing: 8) {
                Text(annotation.body).font(.kit(size: 13)).lineSpacing(3).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 2) {
                    if annotation.stale {
                        Button("Select new range", action: edit).buttonStyle(SmallButtonStyle())
                    } else {
                        NoteAction(icon: .pencilSimple, label: "Edit", action: edit)
                    }
                    NoteAction(icon: .trash, label: "Delete", action: delete)
                }
                .padding(.top, -4).padding(.trailing, -6)
                // Kept in the layout while hidden, so the card doesn't change size.
                .opacity(hovered && !readOnly ? 1 : 0)
                .allowsHitTesting(!readOnly)
                .accessibilityHidden(readOnly)
            }
        }.padding(.horizontal, 12).padding(.vertical, 10).foregroundStyle(theme.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.raised, in: RoundedRectangle(cornerRadius: 4))
            .onHover { hovered = $0 }
            .contextMenu {
                if !readOnly {
                    Button(annotation.stale ? "Select new range" : "Edit", action: edit)
                    Button("Delete", action: delete)
                }
            }
    }
}

/// A 22 pt icon button on a note card.
private struct NoteAction: View {
    @Environment(\.mica) private var theme
    let icon: Icon
    let label: String
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            IconView(icon, size: 12)
                .foregroundStyle(hovered ? theme.text : theme.muted)
                .frame(width: 22, height: 22)
                .background(hovered ? theme.hover : .clear, in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}
