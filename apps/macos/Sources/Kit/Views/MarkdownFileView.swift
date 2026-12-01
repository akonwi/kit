import AppKit
import SwiftUI

/// A Markdown file tab’s header control: Preview and Source, the current
/// one filled. A tab opens rendered; the choice is the workspace's, kept per
/// tab and through window restoration.
struct MarkdownModeToggle: View {
    @Environment(\.mica) private var theme
    let workspace: WorkspaceState
    let pane: WorkspacePane

    var body: some View {
        let source = workspace.showsMarkdownSource(pane)
        HStack(spacing: 2) {
            segment("Preview", selected: !source) { workspace.showMarkdownSource(pane, false) }
            segment("Source", selected: source) { workspace.showMarkdownSource(pane, true) }
        }
        .padding(2)
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border))
        .help(source ? "Show the file’s preview (⇧⌘M)" : "Show the file’s source (⇧⌘M)")
    }

    private func segment(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        MarkdownModeSegment(title: title, selected: selected, action: action)
    }
}

private struct MarkdownModeSegment: View {
    @Environment(\.mica) private var theme
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title).font(.kit(size: 10, weight: .medium))
                .foregroundStyle(selected || hovering ? theme.text : theme.muted)
                .padding(.horizontal, 6).frame(height: 16)
                .background(selected ? theme.hover : .clear, in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A Markdown file's text rendered, following its links: a file link opens
/// the file it names on the same machine, resolved against this file's
/// directory, as a tab in this one's tile; a web link opens as transcript
/// links do.
struct MarkdownFileText: View {
    let workspace: WorkspaceState
    let pane: WorkspacePane
    let source: String
    /// The session's working directory, which decides whether a linked
    /// server path opens as a workspace file or a host file.
    let cwd: String?
    /// The comments a workspace file's preview shows and takes.
    var annotations: MarkdownPreviewAnnotations? = nil
    /// The file's find bar.
    var find: FileFind? = nil

    var body: some View {
        MarkdownDocumentView(source: source, annotations: annotations,
                             showSource: { [workspace, pane] in workspace.showMarkdownSource(pane) },
                             lineReveal: workspace.lineReveal(for: pane),
                             lineRevealed: { [workspace, pane] in workspace.finishLineReveal($0, in: pane) },
                             find: find)
            .environment(\.openURL, .markdownFile(workspace, file: pane, cwd: cwd))
            .environment(\.linkMenu, .markdownFile(workspace, file: pane, cwd: cwd))
    }
}

extension TextLinkHover.LinkActions {
    /// A Markdown file's link menus: Open Link and Open File open as a
    /// plain click does, and a file link names its file as the file's
    /// links resolve.
    @MainActor static func markdownFile(_ workspace: WorkspaceState, file: WorkspacePane, cwd: String?) -> Self {
        let open = OpenURLAction.markdownFile(workspace, file: file, cwd: cwd, externally: { _ in false })
        return .init(open: { open($0) }, file: { [weak workspace] url in
            guard let workspace, let path = FilePaths.path(fromLink: url),
                  let target = MarkdownFiles.pane(forLink: path, in: file, cwd: cwd) else { return nil }
            return workspace.fileActions(for: target)
        })
    }
}

extension OpenURLAction {
    /// Opens links in the Markdown file `file`. See `MarkdownFileText`.
    @MainActor static func markdownFile(_ workspace: WorkspaceState, file: WorkspacePane, cwd: String?,
                                        externally: @escaping @MainActor (URL) -> Bool = clickedExternally) -> OpenURLAction {
        let web = OpenURLAction.workspace(workspace, beside: file, externally: externally)
        return OpenURLAction { [weak workspace] url in
            guard let path = FilePaths.path(fromLink: url) else { web(url); return .handled }
            guard let workspace, let target = MarkdownFiles.pane(forLink: path, in: file, cwd: cwd) else { return .handled }
            let outside = externally(url)
            // A file:// link to a file on this Mac opens in a browser tab, as
            // a transcript's does.
            if BrowserAddress.isLocalFile(url), !outside, workspace.isOnThisMac(target) {
                workspace.openBrowser(url, beside: file)
                return .handled
            }
            workspace.openFile(target, externally: outside) {
                workspace.openLinked(target, from: file, at: FilePaths.lines(fromLink: url))
            }
            return .handled
        }
    }
}

extension WorkspaceState {
    /// Opens a pane a link in `source` names, as a tab in `source`'s tile,
    /// showing `lines` when the link names them.
    func openLinked(_ pane: WorkspacePane, from source: WorkspacePane, at lines: FileLineRange? = nil) {
        if let tile = tile(containing: source), !panes.contains(pane) { focus(tile: tile) }
        open(pane)
        if let lines { reveal(lines, in: pane) }
    }
}
