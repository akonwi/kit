import AVKit
import KitClient
import KitConversationUI
import KitPresentation
import KitTranscript
import SwiftUI

/// A file in the session's project, read-only, with the composer below so a
/// follow-up can go straight back to the agent. Code shows by line, where a
/// tap on a line number starts a comment; a Markdown file shows rendered,
/// with its source one tap away.
///
/// A file elsewhere on the session's server (ADR 0050) shows the same way,
/// and its lines take comments by its absolute path (ADR 0087). Supported
/// images from either location use the image viewer instead of the line view.
///
/// A CSV or TSV file shows as a table (`TableGrid`), or as its lines with
/// the reason when it won't parse. A comment on a row docks its box at the
/// bottom.
///
/// The magnifier, or ⌘F, puts a find bar in the composer's place. It
/// searches what shows: the lines, the rendered Markdown's text, or the
/// table's titles and values. Done brings the composer back and leaves the
/// current match marked.
struct FileScreen: View {
    let path: String
    /// The lines to bring into view and mark, counted from 1.
    var lines: FileLineRange?
    /// Whether the file is outside the session's folder.
    let onServer: Bool
    let client: any FileDownloadClient & AnnotationClient
    let feed: SessionFeed
    let composer: SessionComposer
    let actions: SessionActions
    let interactions: SessionInteractions
    @State private var reader: FileReader
    @State private var colored: (revision: String, lines: [AttributedString])?
    @State private var source: Bool
    /// The lines brought into view and marked: those opened at, or a
    /// comment's whose chip was tapped.
    @State private var focus: ClosedRange<Int>?
    /// Opens a file a link in a Markdown preview names, at its lines.
    var openLink: (OpenedFile) -> Void = { _ in }
    @AppStorage("fileWrapLines") private var wrapLines = false
    @State private var find = FileFind()
    @State private var viewport = FindViewport()
    /// The current match to bring into view in the lines.
    @State private var findReveal: FindReveal?
    /// The match current when the bar closed, which stays marked.
    @State private var kept: FindMatch?
    /// In the preview, the index of each top-level block's first piece.
    @State private var previewStarts: [Int] = []
    /// A CSV or TSV file's table, and what its grid and this screen tell each other.
    @State private var table = DelimitedTableModel()
    @State private var tableLink = TableGridLink()
    /// Plays an animated image; nil for a still one or text.
    @State private var player: AnimatedImagePlayer?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(path: String, lines: FileLineRange? = nil, onServer: Bool = false, client: any FileDownloadClient & AnnotationClient, feed: SessionFeed,
         composer: SessionComposer, actions: SessionActions, interactions: SessionInteractions,
         openLink: @escaping (OpenedFile) -> Void = { _ in }) {
        self.path = path
        self.lines = lines
        self.onServer = onServer
        self.openLink = openLink
        self.client = client
        self.feed = feed
        self.composer = composer
        self.actions = actions
        self.interactions = interactions
        _reader = State(initialValue: FileReader(path: path, onServer: onServer))
        // Comments sit on lines, so a Markdown file opened at some shows its source.
        _source = State(initialValue: lines != nil)
        _focus = State(initialValue: lines.map { $0.start...$0.end })
    }

    private var session: String { feed.identity.session }
    private var markdown: Bool { MarkdownFilePaths.isMarkdown(path) }
    private var annotations: AnnotationState { composer.annotations }

    var body: some View {
        content
            .background(Theme.surface)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .toolbar {
                ToolbarItem(placement: .principal) { header }
                    .sharedBackgroundVisibility(.hidden)
                // Find and the menu share one glass group.
                if reader.text?.content.isEmpty == false {
                    ToolbarItem(placement: .topBarTrailing) { findButton }
                }
                if let player {
                    ToolbarItem(placement: .topBarTrailing) { FilePlaybackButton(player: player) }
                }
                ToolbarItem(placement: .topBarTrailing) { viewMenu }
            }
            .onChange(of: reader.animation.map(ObjectIdentifier.init), initial: true) { makePlayer() }
            .onChange(of: scenePhase == .active) { _, active in player?.isActive = active }
            .onChange(of: reduceMotion) { _, reduce in if reduce { player?.pause() } }
            .onDisappear { player?.isActive = false }
            // Preview and Source get a row of their own, so the name keeps
            // the bar's width.
            .safeAreaBar(edge: .top, spacing: 0) {
                if markdown && reader.image == nil {
                    PreviewSourceSwitch(source: $source)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                // The comment box takes the keyboard while it's open: a
                // table's docks here, as its rows have no room under them.
                if let editor = tableComment, let file = reader.commentable {
                    VStack(spacing: 0) {
                        Divider().overlay(Theme.border)
                        DiffCommentEditor(annotations: annotations, anchor: editor.anchor) {
                            guard let lines = FileComments.lines(editor.anchor, path: file.path) else { return }
                            Task {
                                await annotations.save(client: client, session: session,
                                                       anchor: FileComments.anchor(file, lines: lines),
                                                       editing: editor.editing, replacing: editor.replacing)
                            }
                        }
                    }
                } else if annotations.editor == nil {
                    if find.isOpen {
                        FileFindBar(find: find, close: closeFind)
                    } else if !feed.unavailable {
                        ComposerBar(composer: composer, actions: actions, interactions: interactions, feed: feed,
                                    revealComment: reveal, revealable: { !$0.isDiff && $0.path == commentPath },
                                    focusesEmptySession: false) {
                            feed.reconnect()
                        }
                    }
                }
            }
            // What find searches follows what shows.
            .task(id: FindSource(revision: reader.text?.revision, preview: showsPreview,
                                 table: showsTable ? table.version : nil, open: find.isOpen)) {
                updateFindPieces()
            }
            .task(id: tableInput) {
                if let tableInput { await table.load(tableInput) }
            }
            .task(id: find.isOpen ? find.request : nil) {
                guard find.isOpen else { return }
                await find.refresh()
            }
            .onChange(of: find.revealRequest) { revealMatch() }
            .onChange(of: source) { kept = nil }
            .onChange(of: reader.text?.revision) { kept = nil }
            // A sort renumbers the table's find pieces, so a kept match would mark another cell.
            .onChange(of: table.version) { kept = nil }
            .onAppear {
                find.visibleAnchor = { [viewport] in
                    if find.corpus == .rendered, showsTable, let index = table.findIndex {
                        let top = tableLink.topPosition + 1
                        return FindPosition(piece: index.starts.indices.contains(top) ? index.starts[top] : 0, offset: 0)
                    }
                    if find.corpus == .rendered {
                        return FindPosition(piece: previewStarts.indices.contains(viewport.topBlock)
                                            ? previewStarts[viewport.topBlock] : 0, offset: 0)
                    }
                    return FindPosition(piece: max(0, viewport.topLine - 1), offset: 0)
                }
            }
            .task { await load() }
            .onDisappear { reader.releaseVideo() }
            // Whether comments' lines changed is known when they're read.
            .task(id: reader.text?.revision) {
                guard reader.commentable != nil else { return }
                try? await annotations.refresh(client: client, session: session)
            }
            // Read again when a turn ends, since the agent may have changed it.
            .onChange(of: feed.session?.activeRunID == nil) { _, idle in
                if idle && !VideoPlaybackFile.namesVideo(path) { Task { await load() } }
            }
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                await feed.view()
            }
            .task(id: reader.text?.revision) {
                guard let file = reader.text, colored?.revision != file.revision,
                      let language = DiffHighlighting.language(path) else { return }
                let lines = reader.lines
                guard let spans = await CodeColoring.spans(for: .init(source: lines.joined(separator: "\n"), language: language)),
                      !Task.isCancelled else { return }
                colored = (file.revision, CodeColoring.lines(lines, spans: spans))
            }
    }

    private func load() async {
        await reader.load(client: client, session: session, cwd: feed.session?.cwd)
    }

    // MARK: Find

    /// What decides the text find searches.
    private struct FindSource: Equatable {
        var revision: String?
        var preview: Bool
        /// The table's version while one shows.
        var table: Int?
        var open: Bool
    }

    /// Whether the file shows as rendered Markdown.
    private var showsPreview: Bool { markdown && !source }

    private var findButton: some View {
        Button {
            kept = nil
            find.open()
        } label: {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.text)
        }
        .keyboardShortcut("f", modifiers: .command)
        .accessibilityLabel("Find in File")
        .accessibilityIdentifier("file-find")
    }

    /// Gives find the text that shows, while its bar is open.
    private func updateFindPieces() {
        guard find.isOpen, let file = reader.text else { return }
        find.searchedLines = FileFind.searchedLines(file.content, truncated: file.truncated)
        if showsTable, let index = table.findIndex {
            find.setPieces(index.pieces, corpus: .rendered)
        } else if showsPreview {
            let found = MarkdownFind.pieces(MarkdownContentCache.kit.content(forFile: file.content).blocks)
            previewStarts = found.starts
            find.setPieces(found.pieces, corpus: .rendered)
        } else {
            find.setPieces(reader.lines, corpus: .source)
        }
    }

    /// Closes the bar, keeping its current match marked.
    private func closeFind() {
        kept = find.currentMatch
        find.close()
    }

    /// The current match, or the one kept from a closed bar, when it's in
    /// what shows.
    private func marking(_ corpus: FileFind.Corpus) -> Bool {
        find.corpus == corpus && ((find.isOpen && !find.matches.isEmpty) || kept != nil)
    }

    private func findMarks(_ piece: Int) -> [FindMark] {
        FindMarks.marks(in: piece, matches: find.matches, current: find.current, kept: find.isOpen ? nil : kept)
    }

    /// Asks the lines or the table to show the current match; the preview
    /// shows it itself.
    private func revealMatch() {
        if showsTable, find.corpus == .rendered, let match = find.currentMatch,
           let cell = table.findIndex?.cell(of: match.piece) {
            tableLink.show(position: cell.position, column: cell.column, center: true)
            return
        }
        guard find.corpus == .source, let match = find.currentMatch,
              reader.lines.indices.contains(match.piece) else { return }
        let line = reader.lines[match.piece]
        func characters(_ offset: Int) -> Int {
            line[..<String.Index(utf16Offset: min(offset, line.utf16.count), in: line)].count
        }
        findReveal = FindReveal(request: find.revealRequest, line: match.piece + 1,
                            start: characters(match.range.lowerBound), end: characters(match.range.upperBound))
    }

    /// Brings a comment on this file into view: its row in a table, or its
    /// lines in the source.
    private func reveal(_ note: FileAnnotation) {
        if showsTable {
            if let position = table.positions(showing: note.startLine...note.endLine).first {
                tableLink.show(position: position, column: nil, center: true)
            }
            return
        }
        source = true
        focus = note.startLine...note.startLine
    }

    // MARK: Table

    private var tableFormat: DelimitedTable.Format? { DelimitedTable.Format(path: path) }

    /// What the table parses: a CSV or TSV file's text, once it's read.
    private var tableInput: DelimitedTableModel.Input? {
        guard let tableFormat, let file = reader.text, !file.content.isEmpty else { return nil }
        return .init(source: file.content, format: tableFormat, truncated: file.truncated)
    }

    /// Whether the file shows as a table; one that won't parse shows its lines.
    private var showsTable: Bool { tableInput != nil && table.failure == nil && table.table != nil }

    /// Where a CSV or TSV file that won't parse goes wrong.
    private var failedLine: Int? { tableFormat != nil && table.failure != nil ? table.failureLine : nil }

    /// Whether the file's first parse is still under way.
    private var tableParsing: Bool { tableInput != nil && table.failure == nil && table.table == nil }

    /// The comment being written on this table's rows.
    private var tableComment: AnnotationState.Editor? {
        guard showsTable, let editor = annotations.editor, let file = reader.commentable,
              FileComments.lines(editor.anchor, path: file.path) != nil else { return nil }
        return editor
    }

    /// The source lines the comment being written on this table is on.
    private var tableCommentLines: ClosedRange<Int>? {
        guard let editor = tableComment, let file = reader.commentable else { return nil }
        return FileComments.lines(editor.anchor, path: file.path)
    }

    /// The path this file's comments name: its workspace path, or the
    /// absolute path the server read for a file elsewhere.
    private var commentPath: String { reader.commentable?.path ?? reader.readPath ?? path }

    /// The source lines of this file's comments.
    private var tableNotes: [ClosedRange<Int>] {
        annotations.records.filter { !$0.isDiff && $0.path == commentPath }.map { $0.startLine...max($0.startLine, $0.endLine) }
    }

    /// Opens the comment box on a row's source lines, for a file as read with a revision.
    private var commentOnRow: ((ClosedRange<Int>) -> Void)? {
        guard let file = reader.commentable else { return nil }
        return { lines in
            guard !annotations.pending else { return }
            if annotations.editor != nil { annotations.reselectEditor() }
            annotations.begin(anchor: FileComments.anchor(file, lines: lines))
        }
    }

    private var tableView: some View {
        VStack(spacing: 0) {
            if let status = table.status {
                Text(status)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("file-table-status")
            }
            TableGrid(model: table, tableID: table.tableID, version: table.version, frozen: table.frozenColumns,
                      find: TableGridFind(searches: find.searches, current: find.current, open: find.isOpen, kept: kept),
                      marks: marking(.rendered) ? { findMarks($0) } : { _ in [] },
                      notes: tableNotes, comment: commentOnRow,
                      selected: tableCommentLines, link: tableLink)
            if let note = table.partialNote { FileNote(text: note) }
            if let notice = reader.notice { FileNote(text: notice) }
        }
    }

    // MARK: Header

    private var header: some View {
        let parts = ChangesFormat.split(reader.readPath ?? path)
        return VStack(alignment: .leading, spacing: 1) {
            Text(parts.name)
                .font(.system(size: 16, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .truncationMode(.middle)
            if onServer {
                // Outside the session's folder: say whose machine it's on.
                Text("\(feed.identity.server) · \(String(parts.folder.dropLast()))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .accessibilityIdentifier("file-on-server")
            } else if !parts.folder.isEmpty {
                Text(String(parts.folder.dropLast()))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .frame(minWidth: 0, idealWidth: 10_000, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityLabel(onServer ? "\(reader.readPath ?? path), on \(feed.identity.server)" : path)
    }

    private var viewMenu: some View {
        Menu {
            // Markdown's source always wraps, and a table's values don't.
            if !markdown && !showsTable {
                Toggle("Wrap lines", systemImage: "text.word.spacing", isOn: $wrapLines)
            }
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                .disabled(reader.loading)
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(Theme.text)
                .accessibilityLabel("File options")
        }
        .accessibilityIdentifier("file-menu")
    }

    /// A player for an animated image, starting on the frame already
    /// decoded; it plays at once unless Reduce Motion is on.
    private func makePlayer() {
        player?.isActive = false
        guard let animation = reader.animation, let still = reader.image?.cgImage else { player = nil; return }
        let player = AnimatedImagePlayer(image: animation, maxPixel: animation.frameSide(within: ViewerPage.animatedSide),
                                         playing: !reduceMotion, first: still)
        player.isActive = scenePhase == .active
        self.player = player
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let video = reader.video {
            VStack(spacing: 0) {
                if let error = reader.error {
                    FileNote(text: "Couldn’t refresh. \(error)", warning: true)
                }
                FileVideoPlayer(file: video)
                    .id(video.id)
            }
        } else if let image = reader.image {
            VStack(spacing: 0) {
                if let error = reader.error {
                    FileNote(text: "Couldn’t refresh. \(error)", warning: true)
                }
                ZoomableImage(image: player?.frame.map { Image(decorative: $0, scale: 1) } ?? Image(uiImage: image))
                    .accessibilityIdentifier("file-image")
                if let notice = reader.notice { FileNote(text: notice) }
            }
        } else if let file = reader.text {
            VStack(spacing: 0) {
                if let error = reader.error {
                    FileNote(text: "Couldn’t refresh. \(error)", warning: true)
                }
                if tableFormat != nil, let failure = table.failure {
                    FileNote(text: failure, warning: true)
                }
                if file.content.isEmpty {
                    ContentUnavailableView("This file is empty", systemImage: "doc")
                } else if showsTable {
                    tableView
                } else if tableParsing {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if markdown && !source {
                    ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            preview(file.content)
                                .environment(\.markdownDocument, true)
                                .environment(\.openURL, OpenURLAction { url in
                                    guard FilePaths.path(fromLink: url) != nil else { return .systemAction }
                                    // A relative link starts from this file's folder.
                                    let folder = ((reader.readPath ?? path) as NSString).deletingLastPathComponent
                                    guard let file = OpenedFile.linked(url, cwd: feed.session?.cwd, folder: folder) else { return .discarded }
                                    openLink(file)
                                    return .handled
                                })
                            if let notice = reader.notice { FileNote(text: notice).padding(.horizontal, -20) }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                        .padding(.bottom, 16)
                        .coordinateSpace(.named(FilePreviewBlocks.space))
                    }
                    .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { _, visible in
                        viewport.visible = visible
                    }
                    .onChange(of: find.revealRequest) {
                        guard find.corpus == .rendered, let match = find.currentMatch else { return }
                        let block = MarkdownFind.block(of: match.piece, starts: previewStarts)
                        guard !viewport.shows(block: block) else { return }
                        withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(block, anchor: UnitPoint(x: 0, y: 0.3)) }
                    }
                    .refreshable { await load() }
                    .accessibilityIdentifier("file-preview")
                    }
                } else if reader.commentable == nil {
                    // Without a revision, as for a copy that changed while it
                    // loaded, there's nothing to anchor comments to.
                    ScrollViewReader { proxy in
                        FileLines(lines: reader.lines, longest: reader.longest, colored: colored?.revision == file.revision ? colored?.lines : nil,
                                  wrap: wrapLines || markdown, marked: focus, flagged: failedLine,
                                  findMarks: marking(.source) ? { findMarks($0) } : { _ in [] },
                                  reveal: findReveal, viewport: viewport,
                                  tap: { _ in }, drag: { _ in }, drop: {}) { _ in EmptyView() }
                        .refreshable { await load() }
                        .task(id: "\(file.revision)|\(focus?.description ?? "")") {
                            guard let focus, focus.lowerBound <= reader.lines.count else { return }
                            proxy.scrollTo(focus.lowerBound, anchor: UnitPoint(x: 0, y: 0.35))
                        }
                        .accessibilityIdentifier("file-lines")
                    }
                    if let notice = reader.notice { FileNote(text: notice) }
                } else if let commentable = reader.commentable {
                    ScrollViewReader { proxy in
                        CommentableFile(file: commentable, lines: reader.lines, longest: reader.longest,
                                        colored: colored?.revision == file.revision ? colored?.lines : nil,
                                        wrap: wrapLines || markdown, marked: focus, flagged: failedLine,
                                        findMarks: marking(.source) ? { findMarks($0) } : { _ in [] },
                                        reveal: findReveal, viewport: viewport, annotations: annotations) { anchor, editor in
                            Task {
                                await annotations.save(client: client, session: session, anchor: anchor,
                                                       editing: editor.editing, replacing: editor.replacing)
                            }
                        } remove: { note in
                            Task { await annotations.remove(client: client, session: session, id: note.id) }
                        } complete: { note in
                            if note.complete { return note }
                            do { try await annotations.refresh(client: client, session: session) } catch {
                                annotations.report(error)
                                return nil
                            }
                            return annotations.records.first { $0.id == note.id && $0.complete }
                        }
                        .refreshable { await load() }
                        .task(id: "\(file.revision)|\(focus?.description ?? "")") {
                            guard let focus, focus.lowerBound <= reader.lines.count else { return }
                            proxy.scrollTo(focus.lowerBound, anchor: UnitPoint(x: 0, y: 0.35))
                        }
                    }
                    if let notice = reader.notice { FileNote(text: notice) }
                }
            }
        } else if let error = reader.error {
            ContentUnavailableView {
                Label(error, systemImage: "exclamationmark.triangle")
            } actions: {
                Button("Try Again") { Task { await load() } }
            }
        } else {
            Group {
                if VideoPlaybackFile.namesVideo(path) {
                    VStack(spacing: 12) {
                        Text("Preparing video…").foregroundStyle(Theme.muted)
                        if let progress = reader.progress { ProgressView(value: progress).frame(maxWidth: 200) }
                        else { ProgressView() }
                    }
                } else if let progress = reader.progress {
                    ProgressView(value: progress).frame(maxWidth: 200)
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

extension FileScreen {
    /// A Markdown file's blocks, with find's marks while it has some.
    fileprivate func preview(_ content: String) -> some View {
        let marking = marking(.rendered)
        return FilePreviewBlocks(blocks: MarkdownContentCache.kit.content(forFile: content).blocks, viewport: viewport,
                                 starts: previewStarts, marks: marking ? { findMarks($0) } : nil,
                                 current: marking ? (find.isOpen ? find.currentMatch : kept)
                                     .map { MarkdownFind.block(of: $0.piece, starts: previewStarts) } : nil)
    }
}

private struct FileVideoPlayer: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var player: AVPlayer?
    let file: VideoPlaybackFile

    var body: some View {
        VideoPlayer(player: player)
            .accessibilityIdentifier("file-video")
            .task { player = file.makePlayer() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { player?.pause() }
            }
            .onDisappear {
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                player = nil
            }
    }
}

/// A Markdown file's blocks, as a message's are drawn, each noting where it
/// sits for find. Only the blocks on screen are built, and each marks its
/// own matches, so stepping through a long file's matches stays quick. A
/// bar in the margin marks the block holding the current match.
struct FilePreviewBlocks: View {
    static let space = "file-preview"
    let blocks: [MarkdownContent.Block]
    let viewport: FindViewport
    /// Each block's first piece, and one past the last block's last.
    var starts: [Int] = []
    /// The marks in each piece, while find shows some.
    var marks: ((Int) -> [FindMark])?
    var current: Int?
    @State private var fenceWraps = FenceWrapState()

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                let marked = mark(block, at: index)
                MarkdownBlockView(block: marked.block)
                    .environment(\.findCodeMarks, marked.code)
                    .environment(\.fenceWrap, FenceWrapScope(state: fenceWraps, id: "preview"))
                    .environment(\.fenceWrapPosition, "/\(index)")
                    .overlay(alignment: .leading) {
                        if index == current {
                            Theme.accent.frame(width: 3).offset(x: -12)
                                .accessibilityIdentifier("find-block-bar")
                        }
                    }
                    .onGeometryChange(for: ClosedRange<CGFloat>.self) { proxy in
                        let frame = proxy.frame(in: .named(Self.space))
                        return frame.minY...max(frame.minY, frame.maxY)
                    } action: { viewport.blocks[index] = $0 }
                    .id(index)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Block `index` with its find marks, and the marks of its own code
    /// blocks, by their source.
    func mark(_ block: MarkdownContent.Block, at index: Int) -> (block: MarkdownContent.Block, code: [String: [FindMark]]) {
        guard let marks, index + 1 < starts.count, starts[index] < starts[index + 1] else { return (block, [:]) }
        var next = starts[index]
        var code: [String: [FindMark]] = [:]
        let marked = MarkdownFind.marked(block, marks: marks, next: &next, code: &code)
        return (marked, code)
    }
}

/// Preview and Source for a Markdown file, as two equal capsules in a
/// track the width of the screen.
private struct PreviewSourceSwitch: View {
    @Binding var source: Bool

    var body: some View {
        HStack(spacing: 0) {
            segment("Preview", selected: !source) { source = false }
            segment("Source", selected: source) { source = true }
        }
        .padding(2)
        .frame(height: 32)
        .background(Theme.hover, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("markdown-mode")
    }

    private func segment(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                .foregroundStyle(Theme.text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if selected {
                        Capsule().fill(Theme.surface)
                            .shadow(color: .black.opacity(0.1), radius: 3, y: 2)
                            .overlay { Capsule().strokeBorder(Theme.border, lineWidth: 0.5) }
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A quiet line under or over a file: how much shows, or why it didn't
/// refresh.
private struct FileNote: View {
    let text: String
    var warning = false

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(warning ? Theme.warning : Theme.muted)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.raised)
            .accessibilityIdentifier("file-note")
    }
}

/// A file to show over the session, and the lines to bring into view: one
/// in the session's folder, by its path there, or one elsewhere on the
/// session's server, by its absolute or `~/` path.
struct OpenedFile: Hashable, Identifiable {
    let path: String
    var lines: FileLineRange?
    /// Whether it's outside the session's folder, read from its server.
    var onServer = false
    var id: String { (onServer ? "server:" : "") + path + ":" + (lines?.description ?? "") }

    /// The file a transcript's file link opens, at the lines it names: in
    /// the session's folder `cwd` when it's there, or else on the server.
    /// A relative link starts from `folder`, a Markdown file's folder (in
    /// the session's folder, or absolute or under `~/` for a file elsewhere),
    /// or from the session's folder without one. Nil for another link.
    static func linked(_ url: URL, cwd: String?, folder: String = "") -> OpenedFile? {
        guard let link = FilePaths.path(fromLink: url) else { return nil }
        return at(link, cwd: cwd, folder: folder, lines: FilePaths.lines(fromLink: url))
    }

    /// The file at a path typed or linked, as `linked` finds it.
    static func at(_ path: String, cwd: String?, folder: String = "", lines: FileLineRange? = nil) -> OpenedFile? {
        guard !path.isEmpty, !path.contains("\0"), path != "~" else { return nil }
        var full = path
        if !path.hasPrefix("/"), !path.hasPrefix("~/") {
            if folder.hasPrefix("/") || folder == "~" || folder.hasPrefix("~/") {
                full = folder + "/" + path
            } else {
                // Only a folder that's an absolute path can start a relative one.
                guard let cwd, cwd.hasPrefix("/") else { return nil }
                full = cwd + "/" + (folder.isEmpty ? "" : folder + "/") + path
            }
        }
        // Only the server knows its home, so a path under it goes as it is.
        if full.hasPrefix("~/") {
            guard let home = homeRelative(String(full.dropFirst(2))) else { return nil }
            return OpenedFile(path: home, lines: lines, onServer: true)
        }
        let absolute = FilePaths.clean(full)
        guard absolute != "/" else { return nil }
        if let inside = workspacePath(absolute, cwd: cwd) { return OpenedFile(path: inside, lines: lines) }
        return OpenedFile(path: absolute, lines: lines, onServer: true)
    }

    /// A path under the server's home, cleaned as the Mac cleans one: a `..`
    /// with nothing before it to undo stays, for the server to resolve.
    /// Nil for home itself.
    static func homeRelative(_ relative: String) -> String? {
        var parts: [Substring] = []
        for part in relative.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if let last = parts.last, last != ".." { parts.removeLast() } else { parts.append(part) }
            default: parts.append(part)
            }
        }
        return parts.isEmpty ? nil : "~/" + parts.joined(separator: "/")
    }

    /// The path in the session's folder of an absolute path inside it. A
    /// session whose folder is `/` has every file inside it.
    private static func workspacePath(_ absolute: String, cwd: String?) -> String? {
        if cwd == "/" { return absolute == "/" ? nil : String(absolute.dropFirst()) }
        return ToolPresentation.workspacePath(absolute, cwd: cwd)
    }
}

/// Pause or Play for an animated image, in the file's bar.
private struct FilePlaybackButton: View {
    let player: AnimatedImagePlayer

    var body: some View {
        Button {
            player.toggle()
        } label: {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                .foregroundStyle(Theme.text)
        }
        .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
        .accessibilityIdentifier("file-playback")
    }
}
