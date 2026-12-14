@preconcurrency import CodeEditSourceEditor
import AppKit
import KitConversationUI
import SwiftUI

/// Chooses files on this Mac with the system open panel, the only way a
/// local file opens (ADR 0050), and opens each in a view-only tab.
@MainActor enum LocalFilePanel {
    static func open(into workspace: WorkspaceState) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose files on this Mac to view in Kit."
        panel.prompt = "View"
        panel.begin { [weak workspace] response in
            guard response == .OK, let workspace else { return }
            for url in panel.urls where url.isFileURL { workspace.open(.localFile(url.path)) }
        }
    }
}

/// Where a file outside the workspace is read from.
enum ViewedFileLocation: Equatable {
    /// The session's server, through the session API.
    case server
    /// This Mac, by the app.
    case thisMac

    var label: String {
        switch self {
        case .server: "Server"
        case .thisMac: "This Mac"
        }
    }
}

/// A tab for a file outside the session's workspace (ADR 0050): a host file
/// on the session's server, or a file on this Mac. Text shows in the
/// read-only editor; a supported image shows in the image viewer. The
/// header names the file's machine so the two never read alike. The file
/// loads when the tab first shows, again on Refresh, and again after the
/// session's activity changes, as a workspace file's preview does; a reload
/// keeps the file on screen until the new read arrives. A Markdown file
/// shows rendered until its header's toggle switches it to source.
///
/// A host file's lines take comments as a workspace file's do, in its
/// source, Markdown preview, and table, anchored to its path and the
/// revision its download named (ADR 0087). A file on this Mac is view-only:
/// the server can't read it to check a comment's lines.
struct ExternalFilePane: View {
    @Environment(\.mica) private var theme
    let state: SessionStore
    let pane: WorkspacePane
    @State private var loader = ExternalFileLoader()
    @State private var attempt = 0
    @State private var table = DelimitedTableModel()
    @State private var position = SourceEditorState()

    private var workspace: WorkspaceState { state.ui.workspace }
    private var location: ViewedFileLocation { if case .localFile = pane { .thisMac } else { .server } }
    private var path: String {
        switch pane {
        case .hostFile(let path), .localFile(let path): path
        default: ""
        }
    }
    private var active: Bool { workspace.isVisible(pane) }
    /// The version of the file the tab should show: a Refresh, or activity
    /// that may have changed the file.
    private var version: ExternalFileLoader.Version {
        .init(attempt: attempt, activity: workspace.filePreviews.revision)
    }
    private var tableFormat: DelimitedTable.Format? { DelimitedTable.Format(pane: pane) }
    private var tableInput: DelimitedTableModel.Input? {
        guard let tableFormat, case .loaded(let file, nil) = loader.phase, case .text(let source, let truncated) = file.content
        else { return nil }
        return .init(source: source, format: tableFormat, truncated: truncated)
    }
    private var readsAsTable: Bool {
        DelimitedTable.Format.headsTable(tableFormat, text: tableInput != nil, firstRead: loader.phase == .loading, failure: table.failure)
    }
    private var showsTable: Bool { tableInput != nil && table.failure == nil }
    /// Whether the file shows its preview: Markdown, not switched to source,
    /// or a CSV or TSV file that reads as a table.
    private var rendered: Bool { pane.isMarkdown && !workspace.showsMarkdownSource(pane) || readsAsTable }

    // MARK: Comments

    /// The session's comments client, for a host file: a file on this Mac
    /// takes none.
    private var annotationClient: (any AnnotationClient)? {
        guard case .hostFile = pane, !state.isDemo else { return nil }
        return state.catalogClient as? any AnnotationClient
    }
    /// The host file's text as comments anchor to it: the server's path for
    /// it and the revision its download named. A copy that changed while it
    /// downloaded has no revision.
    private var document: AnnotationDocument? {
        guard annotationClient != nil, case .loaded(let file, nil) = loader.phase,
              case .text(let source, _) = file.content, let revision = loader.whole?.revision else { return nil }
        return AnnotationDocument(hostFile: file.path, revision: revision, content: source)
    }
    /// Whether the file as shown takes comments: it is current, has a
    /// revision to anchor them to, and its server can take them now.
    private var annotatable: Bool {
        document != nil && !loader.reading && loader.note == nil && !state.offline
    }
    /// The comments the preview or table shows and takes, on the file as shown.
    private var previewAnnotations: MarkdownPreviewAnnotations? {
        guard let document, let client = annotationClient else { return nil }
        return MarkdownPreviewAnnotations(document: document, state: state.annotationState, client: client,
                                          session: state.selectedID, canAnnotate: annotatable)
    }
    private var selectedLines: ClosedRange<Int>? {
        guard let document, let ranges = position.cursorPositions, ranges.count == 1 else { return nil }
        return AnnotationSelection.lines(in: document.content, selection: ranges[0].range)
    }
    private func beginAnnotation() {
        guard let document, let lines = selectedLines,
              let anchor = document.anchor((lines.lowerBound - 1)...(lines.upperBound - 1), side: nil) else { return }
        state.annotationState.begin(anchor: anchor)
    }
    private struct Request: Equatable {
        let server: String; let session: String; let version: ExternalFileLoader.Version; let active: Bool
    }

    var body: some View {
        Group {
            if case .loaded(let file, .some(let image)) = loader.phase {
                ImageViewer(workspace: workspace, pane: pane, image: image, title: file.path,
                            note: loader.whole?.changed == true ? "Changed while loading" : nil) { LocationTag(location: location) }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    Rule()
                    if let find = workspace.find(for: pane), find.isOpen {
                        FileFindBar(find: find)
                        Rule()
                    }
                    if let note = loader.note {
                        Text("Showing what loaded before. " + note)
                            .font(.kit(size: 12)).foregroundStyle(theme.muted).padding(12)
                        Rule()
                    }
                    if tableInput != nil, let failure = table.failure {
                        Text(failure).font(.kit(size: 12)).foregroundStyle(theme.warning).padding(12)
                        Rule()
                    }
                    if annotationClient != nil, let file = loader.phase.file {
                        FileAnnotationBanners(annotations: state.annotationState, path: file.path,
                                              revision: loader.whole?.revision ?? "", showsTable: showsTable, rendered: rendered)
                    }
                    content
                }
            }
        }
        .task(id: tableInput) {
            if let tableInput { await table.load(tableInput) }
        }
        .onChange(of: state.annotationState.evidenceConflict) {
            // A comment's lines changed under it: read the file again to
            // choose new ones.
            guard active, annotationClient != nil, let file = loader.phase.file,
                  state.annotationState.selectionDraft?.path == file.path,
                  state.annotationState.evidenceConflict == .staleFile else { return }
            attempt += 1
        }
        .task(id: Request(server: state.serverID, session: state.selectedID, version: version, active: active)) {
            let version = version
            guard loader.needsRead(version, visible: active) else { return }
            if loader.waitsForActivityToSettle(version) {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            if case .hostFile = pane {
                guard !state.isDemo, let client = state.catalogClient as? any FileDownloadClient else {
                    await loader.load(version) { throw ExternalFileUnavailable() }
                    return
                }
                await loader.load(version, download: .init(path: path, session: state.selectedID, client: client))
                if let annotationClient {
                    let annotations = state.annotationState
                    try? await annotations.refresh(client: annotationClient, session: state.selectedID)
                    if let id = annotations.revealed, let stale = annotations.records.first(where: { $0.id == id && $0.stale }) {
                        annotations.inspected = stale; annotations.revealed = nil
                    }
                }
            } else {
                await loader.load(version, read: reader())
            }
        }
    }

    /// Reads a file on this Mac.
    private func reader() -> @MainActor () async throws -> ViewedFile {
        let path = path
        return { try await Task.detached(priority: .userInitiated) { try ViewedFile.readLocal(path: path) }.value }
    }

    private var header: some View {
        HStack(spacing: 12) {
            LocationTag(location: location)
            // A table's tab names its file; its header holds what's about the rows.
            if !readsAsTable {
                Text(loader.phase.file?.path ?? path).font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            Spacer()
            if loader.reading || showsTable && table.loading { KitSpinner() }
            if showsTable, let status = table.status {
                Text(status).font(.kit(size: 11)).foregroundStyle(theme.muted)
            }
            if pane.isMarkdown { MarkdownModeToggle(workspace: workspace, pane: pane) }
            if annotationClient != nil && !rendered {
                AnnotateSelectionButton(annotations: state.annotationState, selectedLines: selectedLines,
                                        annotatable: annotatable, begin: beginAnnotation)
            }
            Button { attempt += 1 } label: { IconView(.arrowClockwise, size: 12) }
                .buttonStyle(.plain).accessibilityLabel("Refresh file").help("Refresh file")
                .disabled(loader.reading)
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
    }

    @ViewBuilder private var content: some View {
        switch loader.phase {
        case .loading:
            Text("Loading file…").foregroundStyle(theme.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 10) {
                Text(message).foregroundStyle(theme.muted).multilineTextAlignment(.center)
                Button("Retry") { attempt += 1 }.buttonStyle(FormButtonStyle()).disabled(loader.reading)
            }
            .font(.kit(size: 12)).padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let file, _):
            if case .text(let source, let truncated) = file.content {
                Group {
                    if showsTable {
                        DelimitedTablePreview(model: table, find: workspace.find(for: pane),
                                              lineReveal: workspace.lineReveal(for: pane),
                                              lineRevealed: { [workspace, pane] in workspace.finishLineReveal($0, in: pane) },
                                              annotations: previewAnnotations)
                    } else if pane.isMarkdown && !workspace.showsMarkdownSource(pane) {
                        MarkdownFileText(workspace: workspace, pane: pane, source: source, cwd: state.selected?.cwd,
                                         annotations: previewAnnotations, find: workspace.find(for: pane))
                    } else if let document, let client = annotationClient {
                        AnnotatedFileEditor(document: document, position: $position, annotations: state.annotationState,
                                            client: client, session: state.selectedID, canAnnotate: annotatable,
                                            lineReveal: workspace.lineReveal(for: pane),
                                            lineRevealed: { [workspace, pane] in workspace.finishLineReveal($0, in: pane) },
                                            find: workspace.find(for: pane))
                            .id("host:" + document.revision + ":" + String(document.content.utf8.count)).clipped()
                    } else {
                        ReadOnlyFileEditor(path: file.path, source: source, lineReveal: workspace.lineReveal(for: pane),
                                           lineRevealed: { [workspace, pane] in workspace.finishLineReveal($0, in: pane) },
                                           find: workspace.find(for: pane))
                    }
                }
                .workspaceFocusTarget(pane)
                .onChange(of: FileFind.searchedLines(source, truncated: truncated), initial: true) {
                    workspace.find(for: pane)?.searchedLines = $1
                }
                FileFooter(text: ExternalFilePhase.footer(size: file.size) +
                           FileFooter.truncation(previewTruncated: truncated, whole: loader.whole, download: loader.download),
                           download: loader.download)
            }
        }
    }
}

/// Why a host file can't be read over this connection.
private struct ExternalFileUnavailable: LocalizedError {
    var errorDescription: String? { "Files outside the working directory are unavailable for this connection." }
}

/// What an external file tab shows, and when it reads its file again.
///
/// The first read shows "Loading file…"; later reads, after a Refresh or
/// session activity, keep the file (or its failure) on screen with a
/// spinner until the new read arrives, so a reload neither flickers nor
/// loses the reader's place. A reload that fails while a file shows keeps
/// the file and says why in `note`.
@MainActor @Observable
final class ExternalFileLoader {
    /// A version of the file the tab should show: the Refresh count and the
    /// session activity the read follows.
    struct Version: Equatable {
        var attempt: Int
        var activity: Int
    }

    private(set) var phase = ExternalFilePhase.loading
    /// Why the latest reload failed while an earlier read still shows.
    private(set) var note: String?
    /// Whether a read is under way.
    private(set) var reading = false
    /// The downloaded text shown (ADR 0074), or nil when the tab shows a
    /// bounded read.
    private(set) var whole: WholeFileDownload.Text?
    let download = WholeFileDownload()
    /// The Refresh count at which the download was cancelled, so the tab
    /// waits for the next Refresh.
    private var cancelled: Int?
    private let downloadStore: FileDownloadStore

    /// A host file to download, and where from.
    struct Download {
        let path: String
        let session: String
        let client: any FileDownloadClient
    }

    init(downloadStore: FileDownloadStore = .shared) { self.downloadStore = downloadStore }
    /// The version last read to completion, so showing the tab again
    /// doesn't reread it.
    private var completed: Version?
    private var generation = 0

    /// Whether the tab should read `version`: it shows, and hasn't read it.
    func needsRead(_ version: Version, visible: Bool) -> Bool {
        visible && completed != version && cancelled != version.attempt
    }

    /// Whether a read of `version` follows only session activity on a file
    /// already read, so it waits out a burst of activity first.
    func waitsForActivityToSettle(_ version: Version) -> Bool {
        guard let completed else { return false }
        return completed.attempt == version.attempt
    }

    /// Reads `version` of a host file with one download (ADR 0074), unless a
    /// later read starts or the task is cancelled first.
    func load(_ version: Version, download source: Download) async {
        await load(version) { [self] generation in
            switch await download.load(.host(path: source.path), session: source.session, client: source.client, images: true,
                                       store: downloadStore) {
            case .text(let text):
                let file = ViewedFile(path: text.path.isEmpty ? source.path : text.path,
                                      size: text.size ?? Int64(text.content.utf8.count),
                                      content: .text(text.content, truncated: text.limited))
                return (await ExternalFilePhase.loaded(file), text)
            case .image(let image, let revision, let changed):
                // An image has no text; this records its revision for the
                // next reload and whether it changed while it downloaded.
                let text = WholeFileDownload.Text(content: "", path: image.file.path, revision: revision, size: image.file.size,
                                                  limited: false, changed: changed)
                return (.loaded(image.file, image.loaded), text)
            case .binary:
                return (.failed(ViewedFileError.unsupported.localizedDescription), nil)
            case .lineTooLong:
                return (.failed(WholeFileDownload.lineTooLongMessage), nil)
            case .stopped:
                guard !Task.isCancelled, self.generation == generation else { return nil }
                if case .failed(let message) = download.state { return (.failed(message), nil) }
                cancelled = version.attempt
                return (.failed("Loading canceled."), nil)
            }
        }
    }

    /// Reads `version` with `read`, as a file on this Mac is read, unless a
    /// later read starts or the task is cancelled first.
    func load(_ version: Version, read: @MainActor () async throws -> ViewedFile) async {
        await load(version) { _ in
            do {
                return (await ExternalFilePhase.loaded(try await read()), nil)
            } catch is CancellationError {
                return nil
            } catch {
                return (.failed(error.localizedDescription), nil)
            }
        }
    }

    /// Reads `version` with `next`, which returns what the tab shows and the
    /// download it shows, or nil to show nothing new.
    private func load(_ version: Version,
                      _ next: @MainActor (Int) async -> (ExternalFilePhase, WholeFileDownload.Text?)?) async {
        generation += 1
        let generation = generation
        reading = true
        defer { if self.generation == generation { reading = false } }
        cancelled = nil
        guard let (next, text) = await next(generation), !Task.isCancelled, self.generation == generation else { return }
        if case .failed(let message) = next, phase.file != nil {
            note = message
        } else if let text, let whole, text.revision != nil, text.revision == whole.revision, text.limited == whole.limited,
                  phase.file != nil {
            // The copy shown is current; it stays as it is.
            note = nil
        } else {
            phase = next
            whole = text
            note = nil
        }
        completed = version
    }
}

/// What an external file tab shows.
enum ExternalFilePhase: Equatable {
    case loading
    case failed(String)
    /// The file and, for an image, its decoded form.
    case loaded(ViewedFile, LoadedImage?)

    var file: ViewedFile? { if case .loaded(let file, _) = self { file } else { nil } }

    /// The phase a read file shows, decoding an image off the main actor.
    static func loaded(_ file: ViewedFile) async -> ExternalFilePhase {
        guard case .image(let data, _, _, _) = file.content else { return .loaded(file, nil) }
        guard let image = await Task.detached(priority: .userInitiated, operation: { LoadedImage(data: data) }).value else {
            return .failed(ViewedFileError.unsupported.localizedDescription)
        }
        return .loaded(file, image)
    }

    /// The text footer: read-only and the file's size.
    static func footer(size: Int64) -> String {
        "Read-only · " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.loading, .loading): true
        case (.failed(let a), .failed(let b)): a == b
        case (.loaded(let a, let x), .loaded(let b, let y)): a == b && (x == nil) == (y == nil)
        default: false
        }
    }
}

/// The machine an external file is on, ahead of its path.
struct LocationTag: View {
    @Environment(\.mica) private var theme
    let location: ViewedFileLocation

    var body: some View {
        Text(location.label).font(.kit(size: 10, weight: .medium)).foregroundStyle(theme.muted)
            .padding(.horizontal, 6).frame(height: 18)
            .background(theme.hover, in: RoundedRectangle(cornerRadius: 3))
            .accessibilityLabel("On " + location.label)
    }
}
