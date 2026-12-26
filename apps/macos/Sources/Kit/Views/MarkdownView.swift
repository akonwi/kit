import AppKit
import KitHighlighting
import KitPresentation
import KitTranscript
import OSLog
import SwiftUI

struct MarkdownView: View {
    @Environment(\.markdownImages) private var resolver
    let source: String
    var onSections: (([TranscriptReadingSection]) -> Void)? = nil
    /// Body text size; the transcript reads at 14 pt, docked details at 12.
    var size: CGFloat = 14
    /// Draws headings at the body size, for summaries inside a detail well.
    var compactHeadings = false

    var body: some View {
        let content = MarkdownContentCache.kit.content(for: source)
        MarkdownBlocks(blocks: content.blocks, images: MarkdownImageResolver.references(source, content: content), measureSections: onSections != nil,
                       compactHeadings: compactHeadings, size: size)
            .coordinateSpace(name: "markdownSections")
            .onPreferenceChange(MarkdownSectionFrames.self) { frames in
                guard onSections != nil else { return }
                let blocks = MarkdownContentCache.kit.content(for: source).blocks
                let sections = blocks.enumerated().compactMap { index, block -> TranscriptReadingSection? in
                    guard let offset = frames[index] else { return nil }
                    if case .heading(_, let title) = block {
                        return TranscriptReadingSection(id: index, title: String(title.characters), offset: offset)
                    }
                    return index == 0 ? TranscriptReadingSection(id: index, title: "Overview", offset: offset) : nil
                }
                onSections?(sections)
            }
            .font(.kit(size: size)).textSelection(.enabled)
    }
}

struct MarkdownBlocks: View {
    @Environment(\.mica) private var theme
    @Environment(\.fenceWrapPosition) private var position
    let blocks: [MarkdownContent.Block]
    @Environment(\.markdownImages) private var resolver
    var images: [Int: MarkdownImageResolver.Reference] = [:]
    var measureSections = false
    var compactHeadings = false
    var size: CGFloat = 14

    var body: some View {
        VStack(alignment: .leading, spacing: MarkdownDocumentRow.blockSpacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                Group {
                    switch block {
                    case .paragraph(let value):
                        if let image = images[index] {
                            MarkdownImageView(resolver: resolver ?? .shared, reference: image, maxWidth: 480) {
                                MarkdownInline(value: value, lineSpacing: 5)
                            }.loadsOnAppear()
                        } else { MarkdownInline(value: value, lineSpacing: 5) }
                    case .heading(let level, let value):
                        MarkdownInline(value: value,
                                       font: Typography.shared.font(size: compactHeadings ? size : level == 1 ? 20 : level == 2 ? 17 : 15,
                                                                    weight: .semibold, mono: false))
                            .padding(.top, compactHeadings ? 2 : 4)
                            .accessibilityAddTraits(.isHeader)
                    case .code(let language, let value): CodeBlock(language: language, source: value)
                    case .mermaid(let diagram): MermaidBlock(diagram: diagram)
                    case .figure(let figure): FigureBlockView(block: figure)
                    case .quote(let children):
                        MarkdownBlocks(blocks: children, compactHeadings: compactHeadings, size: size)
                            .padding(.leading, 14)
                            .overlay(alignment: .leading) { Rectangle().fill(theme.border).frame(width: 2) }
                    case .callout(let callout): CalloutBlock(callout: callout, compactHeadings: compactHeadings, size: size)
                    case .list(let items):
                        VStack(alignment: .leading, spacing: MarkdownDocumentRow.itemSpacing) {
                            ForEach(Array(items.enumerated()), id: \.offset) { number, item in
                                MarkdownListItem(item: item, compactHeadings: compactHeadings, size: size)
                                    .environment(\.fenceWrapPosition, position + "/\(index).\(number)")
                            }
                        }
                    case .table(let table): MarkdownTable(table: table)
                    case .rule: Rule().padding(.vertical, 4)
                    case .properties(let properties): MarkdownProperties(properties: properties)
                    }
                }
                .environment(\.fenceWrapPosition, position + "/\(index)")
                .background {
                    if measureSections && isSectionStart(block, index: index) {
                        GeometryReader { geometry in
                            Color.clear.preference(key: MarkdownSectionFrames.self,
                                value: [index: geometry.frame(in: .named("markdownSections")).minY])
                        }
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func isSectionStart(_ block: MarkdownContent.Block, index: Int) -> Bool {
        if index == 0 { return true }
        if case .heading = block { return true }
        return false
    }
}

/// A GitHub alert as a tinted card: its kind's icon and name, its title,
/// then its blocks. The wash and edge mix the kind's color into the surface,
/// so a theme sets them through its accent, success, warning, and danger
/// colors; note and important share the accent.
private struct CalloutBlock: View {
    @Environment(\.mica) private var theme
    let callout: Callout
    var compactHeadings = false
    var size: CGFloat = 14

    private var color: Color {
        switch callout.kind {
        case .note, .important: theme.accent
        case .tip: theme.success
        case .warning: theme.warning
        case .caution: theme.danger
        }
    }

    private var icon: Icon {
        switch callout.kind {
        case .note: .info
        case .tip: .lightbulb
        case .important: .warningCircle
        case .warning: .warning
        case .caution: .warningOctagon
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                IconView(icon, size: 14).foregroundStyle(color)
                (Text(callout.kind.label).foregroundStyle(color)
                    + Text(callout.title.isEmpty ? "" : " · \(callout.title)").foregroundStyle(theme.text))
                    .font(.kit(size: 13, weight: .semibold))
            }
            if !callout.blocks.isEmpty {
                MarkdownBlocks(blocks: callout.blocks, compactHeadings: compactHeadings, size: size)
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.surface.mix(with: color, by: theme.dark ? 0.10 : 0.07), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.surface.mix(with: color, by: theme.dark ? 0.35 : 0.30)))
    }
}

private struct MarkdownListItem: View {
    @Environment(\.mica) private var theme
    let item: MarkdownContent.Item
    var compactHeadings = false
    var size: CGFloat = 14

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(item.marker).foregroundStyle(theme.muted)
                .frame(minWidth: 18, alignment: .trailing)
            MarkdownBlocks(blocks: item.blocks, compactHeadings: compactHeadings, size: size)
        }
    }
}

/// One row of a Markdown document shown whole, as a file tab shows one: a
/// top-level block, or one item of a top-level list, so that a long list is
/// built only as far as it is shown. Each row keeps the space a message puts
/// before it, and knows the source lines it shows.
struct MarkdownDocumentRow: Identifiable, Equatable {
    enum Content: Equatable {
        case block(MarkdownContent.Block)
        case item(MarkdownContent.Item)
    }

    static let blockSpacing: CGFloat = 10
    static let itemSpacing: CGFloat = 8

    let id: Int
    let content: Content
    /// The space above the row.
    let gap: CGFloat
    /// The 1-based source lines the row shows, or nil where unknown.
    var lines: ClosedRange<Int>? = nil

    /// The rows of `content`, in order.
    static func rows(_ content: MarkdownContent) -> [Self] {
        var rows: [Self] = []
        for (index, block) in content.blocks.enumerated() {
            let gap: CGFloat = rows.isEmpty ? 0 : blockSpacing
            let lines = content.lines.indices.contains(index) ? content.lines[index] : nil
            if case .list(let items) = block, !items.isEmpty {
                for (offset, item) in items.enumerated() {
                    rows.append(.init(id: rows.count, content: .item(item), gap: offset == 0 ? gap : itemSpacing,
                                      lines: item.lines ?? lines))
                }
            } else {
                rows.append(.init(id: rows.count, content: .block(block), gap: gap, lines: lines))
            }
        }
        return rows
    }

    /// The row a 1-based source line shows in: the last row starting at or
    /// before it, or the first row for a line before them all.
    static func row(of line: Int, in rows: [Self]) -> Int? {
        rows.last { ($0.lines?.lowerBound ?? .max) <= line }?.id ?? rows.first?.id
    }

    /// The rows that show any of `lines`, or, for lines between rows, the
    /// row before them, as `row(of:in:)` finds it.
    static func rows(showing lines: FileLineRange, in rows: [Self]) -> [Int] {
        let showing = rows.filter { row in
            row.lines.map { $0.lowerBound <= lines.end && $0.upperBound >= lines.start } ?? false
        }.map(\.id)
        if !showing.isEmpty { return showing }
        return row(of: lines.start, in: rows).map { [$0] } ?? []
    }
}

/// The comments on a Markdown file that its preview shows and takes:
/// anchored, as in its source, to source lines, here a block's.
@MainActor struct MarkdownPreviewAnnotations {
    let document: AnnotationDocument
    let state: AnnotationState
    let client: any AnnotationClient
    let session: String
    /// Whether the file as shown can take new comments.
    let canAnnotate: Bool

    /// The current comments on the file as shown.
    var notes: [FileAnnotation] {
        state.records.filter { !$0.stale && document.range($0.anchor) != nil }
    }

    /// Begins a comment on 1-based source lines.
    func begin(_ lines: ClosedRange<Int>) {
        guard let anchor = document.anchor((lines.lowerBound - 1)...(lines.upperBound - 1), side: nil) else { return }
        state.begin(anchor: anchor)
    }

    func edit(_ note: FileAnnotation) {
        let state = state, client = client, session = session
        Task { @MainActor in
            do {
                try await state.refresh(client: client, session: session)
                guard let fresh = state.records.first(where: { $0.id == note.id }), fresh.complete else { return }
                if fresh.stale { state.inspected = fresh } else { state.begin(anchor: fresh.anchor, editing: fresh) }
            } catch { state.report(error) }
        }
    }

    func delete(_ note: FileAnnotation) {
        let state = state, client = client, session = session
        Task { await state.remove(client: client, session: session, id: note.id) }
    }
}

/// A whole Markdown document, such as a file, rendered as the transcript
/// renders a message, in a reading column as wide as the transcript's, or
/// filling the pane when the transcript does. It parses off the main actor
/// and builds only the rows in view; while a new source parses, the last
/// one stays. A document past what renders (see
/// `MarkdownFiles.renderable`) says so, offering `showSource`.
///
/// With `annotations`, a hovered block offers a + in the margin that
/// comments on the block's source lines; a saved comment sits under the
/// block holding its last line, and a revealed one is scrolled to.
struct MarkdownDocumentView: View {
    @Environment(\.mica) private var theme
    @Environment(\.transcriptFullWidth) private var fullWidth
    let source: String
    var annotations: MarkdownPreviewAnnotations? = nil
    var showSource: (() -> Void)? = nil
    /// Lines to scroll to and highlight once, as a followed link asks.
    var lineReveal: FileLineReveal? = nil
    /// Called once `lineReveal` shows.
    var lineRevealed: ((FileLineReveal) -> Void)? = nil
    /// The file's find bar, which searches the rendered text.
    var find: FileFind? = nil
    /// The reading column's widest.
    static let columnWidth: CGFloat = 844
    /// The margin a row's + sits in.
    static let gutterWidth: CGFloat = 18
    /// The rows of the source last parsed, or nil for one past what renders.
    @State private var parsed: (source: String, rows: [MarkdownDocumentRow]?, find: MarkdownFind.Index)?
    /// The rows on screen, by ID, where a find starts and whose current
    /// match needs no scrolling to.
    @State private var visibleRows: Set<Int> = []
    @State private var flashing: UInt64?
    /// The rows a followed link's lines are in, highlighted until the next
    /// click in the document.
    @State private var highlighted: Set<Int> = []
    /// Whether the document has the keyboard, as it takes it back from a
    /// closed find bar.
    @FocusState private var focused: Bool
    /// The Wrap choices on fenced cards, kept while the preview is open as
    /// the lazy stack rebuilds rows.
    @State private var fenceWraps = FenceWrapState()

    enum Entry: Identifiable {
        case row(MarkdownDocumentRow)
        case note(FileAnnotation)
        case editor
        var id: String {
            switch self {
            case .row(let row): "row-\(row.id)"
            case .note(let note): "note-\(note.id)"
            case .editor: "editor"
            }
        }
    }

    /// Each row, then the comments whose last line it shows, with the editor
    /// in place of the comment it edits or after a new one's row.
    func entries(_ rows: [MarkdownDocumentRow]) -> [Entry] {
        guard let annotations else { return rows.map(Entry.row) }
        let editor = annotations.state.editor
        var after: [Int: [Entry]] = [:]
        for note in annotations.notes {
            guard let row = MarkdownDocumentRow.row(of: note.endLine, in: rows) else { continue }
            after[row, default: []].append(editor?.editing == note.id ? .editor : .note(note))
        }
        if let editor, editor.editing == nil, let lines = annotations.document.range(editor.anchor),
           let row = MarkdownDocumentRow.row(of: lines.upperBound + 1, in: rows) {
            after[row, default: []].append(.editor)
        }
        return rows.flatMap { [Entry.row($0)] + (after[$0.id] ?? []) }
    }

    var body: some View {
        Group {
            if let parsed, parsed.rows == nil {
                VStack(spacing: 10) {
                    Text("This file is too large or too deeply nested to render.").foregroundStyle(theme.muted)
                    if let showSource { Button("Show Source", action: showSource).buttonStyle(FormButtonStyle()) }
                }
                .font(.kit(size: 12)).padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: annotations?.state.revealToken, initial: true) {
                    // A comment revealed on a file that can't render shows in its source.
                    guard let annotations, let id = annotations.state.revealed,
                          annotations.notes.contains(where: { $0.id == id }) else { return }
                    showSource?()
                }
                .onChange(of: lineReveal, initial: true) {
                    // So do lines a link names; the source shows them.
                    if lineReveal != nil { showSource?() }
                }
            } else {
                let rows = parsed?.rows ?? []
                ScrollViewReader { proxy in
                    KitScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(entries(rows)) { entry in entryView(entry) }
                        }
                        .scrollTargetLayout()
                        .frame(maxWidth: TranscriptLayout.maxWidth(Self.columnWidth, fullWidth: fullWidth),
                               alignment: .leading)
                        .padding(.leading, 24 - Self.gutterWidth - 6).padding(.trailing, 24).padding(.vertical, 20)
                        .frame(maxWidth: .infinity)
                    }
                    .font(.kit(size: 14)).textSelection(.enabled)
                    .background(TextLinkHoverRegion(color: theme.accent))
                    .background(MouseDownMonitor { if !highlighted.isEmpty { highlighted = [] } })
                    .onChange(of: annotations?.state.revealToken, initial: true) { reveal(rows, proxy: proxy) }
                    .onChange(of: lineReveal, initial: true) { revealLines(rows, proxy: proxy) }
                    .onChange(of: parsed?.source) { reveal(rows, proxy: proxy); revealLines(rows, proxy: proxy) }
                    .onScrollTargetVisibilityChange(idType: String.self) { ids in
                        visibleRows = Set(ids.compactMap { $0.hasPrefix("row-") ? Int($0.dropFirst(4)) : nil })
                    }
                    .onChange(of: find?.revealRequest) { revealMatch(proxy: proxy) }
                    // A file's document takes the keyboard back from its
                    // closed find bar, so the keys scroll it.
                    .focusable(find != nil)
                    .focusEffectDisabled()
                    .focused($focused)
                    .onChange(of: find?.dismissRequest) {
                        if find?.corpus == .rendered { focused = true }
                    }
                }
            }
        }
        .task(id: source) {
            let source = source
            let (rows, index) = await Task.detached(priority: .userInitiated) { () -> ([MarkdownDocumentRow]?, MarkdownFind.Index) in
                guard MarkdownFiles.renderable(source) else { return (nil, MarkdownFind.Index(rows: [])) }
                let rows = MarkdownDocumentRow.rows(MarkdownContent(file: source, links: .kit))
                return (rows, MarkdownFind.Index(rows: rows))
            }.value
            guard !Task.isCancelled else { return }
            parsed = (source, rows, index)
        }
        .onChange(of: FindTarget(find: find, version: parsed?.source), initial: true) { connectFind() }
    }

    @ViewBuilder private func entryView(_ entry: Entry) -> some View {
        switch entry {
        case .row(let row):
            let found = findMarks(row)
            MarkdownPreviewRow(row: found.row, annotations: annotations, highlighted: highlighted.contains(row.id),
                               findCurrent: found.current)
                .environment(\.findCodeMarks, found.code)
                .environment(\.fenceWrap, FenceWrapScope(state: fenceWraps, id: "row-\(row.id)"))
                .padding(.top, row.gap)
        case .note(let note):
            if let annotations {
                AnnotationNote(annotation: note, edit: { annotations.edit(note) }, delete: { annotations.delete(note) })
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.accent.opacity(flashing == note.id ? 1 : 0), lineWidth: 1))
                    .font(.kit(size: 13)).textSelection(.disabled)
                    .padding(.leading, Self.gutterWidth + 6).padding(.top, 8)
            }
        case .editor:
            if let annotations {
                AnnotationInput(annotations: annotations.state, client: annotations.client, session: annotations.session,
                                cancel: { annotations.state.cancelEditor() })
                    .font(.kit(size: 13))
                    .padding(.leading, Self.gutterWidth + 6).padding(.top, 8)
            }
        }
    }

    /// Scrolls to the lines a followed link names, once this source is
    /// parsed, and highlights the rows showing them.
    private func revealLines(_ rows: [MarkdownDocumentRow], proxy: ScrollViewProxy) {
        guard let reveal = lineReveal, parsed?.source == source, !rows.isEmpty else { return }
        let ids = MarkdownDocumentRow.rows(showing: reveal.lines, in: rows)
        highlighted = Set(ids)
        // A few rows centre on the middle one; more start at the top, so the
        // first of them shows.
        if let first = ids.first {
            let few = ids.count <= 3
            withAnimation { proxy.scrollTo("row-\(few ? ids[ids.count / 2] : first)", anchor: few ? .center : .top) }
        }
        lineRevealed?(reveal)
    }

    /// Gives the find bar this document's rendered text, and where to start.
    private func connectFind() {
        guard let find, let parsed else { return }
        let index = parsed.find
        find.setPieces(index.pieces, corpus: .rendered)
        find.visibleAnchor = {
            guard let top = self.visibleRows.min() else { return .start }
            return FindPosition(piece: index.starts[min(top, index.starts.count - 1)], offset: 0)
        }
        find.selectedText = { nil }
    }

    /// `row` with the find bar's matches in it marked, its code blocks'
    /// marks, and whether it holds the current match.
    private func findMarks(_ row: MarkdownDocumentRow) -> (row: MarkdownDocumentRow, code: [String: [FindCodeMark]], current: Bool) {
        guard let find, find.isOpen, find.corpus == .rendered, !find.matches.isEmpty,
              let index = parsed?.find else { return (row, [:], false) }
        let pieces = index.pieces(of: row.id)
        guard !pieces.isEmpty,
              let first = FileFind.following(find.matches, anchor: FindPosition(piece: pieces.lowerBound, offset: 0)),
              find.matches[first].piece >= pieces.lowerBound else { return (row, [:], false) }
        var marks: [Int: [(range: Range<Int>, mark: FindMark)]] = [:]
        var current = false
        var position = first
        while position < find.matches.count, find.matches[position].piece < pieces.upperBound {
            let match = find.matches[position]
            let isCurrent = position == find.current
            current = current || isCurrent
            marks[match.piece - pieces.lowerBound, default: []].append((match.range, isCurrent ? .current : .match))
            position += 1
        }
        let marked = MarkdownFind.marked(row, marks: marks)
        return (marked.row, marked.code, current)
    }

    /// Scrolls the current find match's row to the middle of the view
    /// unless it's already on screen.
    private func revealMatch(proxy: ScrollViewProxy) {
        guard let match = find?.currentMatch, let row = parsed?.find.row(of: match.piece),
              !visibleRows.contains(row) else { return }
        proxy.scrollTo("row-\(row)", anchor: .center)
    }

    /// Scrolls to a comment revealed on this file, briefly outlining it.
    private func reveal(_ rows: [MarkdownDocumentRow], proxy: ScrollViewProxy) {
        guard let annotations, !rows.isEmpty, let id = annotations.state.revealed,
              let note = annotations.notes.first(where: { $0.id == id }) else { return }
        annotations.state.revealed = nil
        flashing = id
        withAnimation { proxy.scrollTo("note-\(id)", anchor: .center) }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            if flashing == note.id { flashing = nil }
        }
    }
}

/// A preview row: a margin holding, while the pointer is over the row and
/// it can take a comment, a + that comments on the row's source lines, and
/// an accent bar where comments cover them; then the rendered row.
private struct MarkdownPreviewRow: View {
    @Environment(\.mica) private var theme
    let row: MarkdownDocumentRow
    let annotations: MarkdownPreviewAnnotations?
    /// Whether a followed link's lines are in the row.
    var highlighted = false
    /// Whether the row holds the find bar's current match.
    var findCurrent = false
    @State private var hovering = false

    private var lines: ClosedRange<Int>? {
        guard let lines = row.lines, lines.count <= AnnotationSelection.maximumLines else { return nil }
        return lines
    }
    private var annotated: Bool {
        guard let annotations, let lines = row.lines else { return false }
        return annotations.notes.contains { $0.startLine <= lines.upperBound && $0.endLine >= lines.lowerBound }
    }
    private var offers: Bool {
        guard let annotations, lines != nil else { return false }
        let state = annotations.state
        return hovering && annotations.canAnnotate && state.editor == nil && !state.pending && !state.uncertain
    }

    /// Hovering only shows, enables, and exposes the +, which sits in an
    /// overlay: it never changes a row's size or structure. A lazy stack
    /// re-measures rows whose layout changes, and the hover update SwiftUI
    /// runs after every layout would otherwise flip `hovering` as rows
    /// settle under a still pointer, with no end to the loop.
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ZStack(alignment: .top) {
                if annotated || highlighted || findCurrent {
                    RoundedRectangle(cornerRadius: 1.5).fill(theme.accent).frame(width: 3).frame(maxHeight: .infinity)
                        .accessibilityIdentifier(findCurrent ? "find-current-row" : "")
                }
            }
            .frame(width: MarkdownDocumentView.gutterWidth)
            .frame(maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .top) {
                if let lines, let annotations {
                    let offers = offers
                    Button { annotations.begin(lines) } label: {
                        IconView(.plus, size: 10).foregroundStyle(theme.surface)
                            .frame(width: 16, height: 16)
                            .background(theme.accent, in: RoundedRectangle(cornerRadius: 3))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(lines.count == 1 ? "Comment on line \(lines.lowerBound)" : "Comment on lines \(lines.lowerBound)–\(lines.upperBound)")
                    .accessibilityLabel("Comment on this block")
                    .opacity(offers ? 1 : 0)
                    .allowsHitTesting(offers)
                    .disabled(!offers)
                    .accessibilityHidden(!offers)
                }
            }
            Group {
                switch row.content {
                case .block(let block): MarkdownBlocks(blocks: [block])
                case .item(let item): MarkdownListItem(item: item)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                // A followed link's lines tint their rows, as a selection does.
                if highlighted {
                    RoundedRectangle(cornerRadius: 4).fill(theme.accent.opacity(0.12)).padding(-4)
                        .accessibilityIdentifier("linked-lines")
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .background(CommentSourceRegion(lines: { [annotations, lines] in
            // A selection in the block comments on its source lines (ADR 0070).
            guard let annotations, let lines, annotations.canAnnotate else { return nil }
            let state = annotations.state
            guard state.editor == nil, !state.pending, !state.uncertain else { return nil }
            return { annotations.begin(lines) }
        }))
    }
}

struct MarkdownInline: View {
    @Environment(\.mica) private var theme
    @Environment(\.transcriptSessionLink) private var sessionLink
    @Environment(\.textCommentMarks) private var commentMarks
    @Environment(\.markdownTextStyle) private var textStyle
    let value: AttributedString
    var expandsVertically = true
    /// The text's font and colour. A caller that styles it with `.font` or
    /// `.foregroundStyle` can't have that read back once resolved, so it
    /// passes them here instead.
    var font: NSFont? = nil
    var color: NSColor? = nil
    /// Extra space between lines, as `Text.lineSpacing` gives.
    var lineSpacing: CGFloat = 0

    /// By default, every line, whatever height it's offered. A list is placed at its
    /// height and its stack shares that out among the items; text that
    /// could shrink would let an item wrapping above a sublist, beside an
    /// item that wraps as much, take less than it needs and end in an
    /// ellipsis.
    var body: some View {
        SelectableText(value: styled, color: color ?? textStyle?.color ?? NSColor(theme.text),
                       font: font ?? textStyle?.font ?? Typography.shared.font(size: 14, weight: .regular, mono: false),
                       lineSpacing: lineSpacing)
            .fixedSize(horizontal: false, vertical: expandsVertically)
    }

    private var styled: AttributedString {
        var text = value
        for run in Array(text.runs) where run.inlinePresentationIntent?.contains(.code) == true {
            text[run.range].font = .kit(size: 12, design: .monospaced)
            text[run.range].backgroundColor = theme.raised
        }
        for run in Array(text.runs) {
            switch run[FindMarkAttribute.self] {
            case .current?:
                text[run.range].backgroundColor = theme.accent
                text[run.range].foregroundColor = theme.surface
            case .match?:
                text[run.range].backgroundColor = theme.accent.opacity(0.22)
            case nil: break
            }
        }
        if !commentMarks.isEmpty {
            let shown = String(SessionMentions.presented(value, link: sessionLink, theme: theme).characters)
            text = TextCommentMarking.marked(text, commentMarks, theme: theme, shown: shown)
        }
        return SessionMentions.presented(text, link: sessionLink, theme: theme)
    }
}

extension SessionMentions {
    /// `text` with each mention link drawn as `#` and its session's title in
    /// accent on the composer's mention tint. A session the app doesn't know
    /// reads `#unknown session`, muted and not a link. Without a session
    /// context, as outside a transcript, the token stays as written.
    @MainActor static func presented(_ text: AttributedString, link: TranscriptSessionLink?, theme: MicaTheme) -> AttributedString {
        var result = text
        // Replace from the end, by offset, so earlier spans stay where they were.
        for (url, original) in text.runs[\.link].reversed() {
            guard let url, let id = session(in: url) else { continue }
            let start = text.characters.distance(from: text.startIndex, to: original.lowerBound)
            let length = text.characters.distance(from: original.lowerBound, to: original.upperBound)
            let lower = result.characters.index(result.startIndex, offsetBy: start)
            let range = lower..<result.characters.index(lower, offsetBy: length)
            guard let link else { result[range].link = nil; continue }
            let title = link.title(id)
            var piece = AttributedString(label(title: title))
            piece.inlinePresentationIntent = text[original].runs.first?.inlinePresentationIntent
            if title != nil {
                piece.link = url
                piece.foregroundColor = theme.accent
                piece.backgroundColor = theme.accent.opacity(0.14)
            } else {
                piece.foregroundColor = theme.muted
                piece.backgroundColor = theme.raised
            }
            result.replaceSubrange(range, with: piece)
        }
        return result
    }
}

private struct MarkdownTable: View {
    @Environment(\.mica) private var theme
    let table: MarkdownContent.TableContent

    /// Columns share the width the table is offered, and a table too narrow
    /// for readable columns scrolls sideways at their narrowest. The table's
    /// size depends only on that offered width, never on which container
    /// encloses it, so a lazy stack measures a table off screen exactly as
    /// it lays it out on screen.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid
            KitScrollView(.horizontal) { grid }
        }
        .background(theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.border, lineWidth: 1))
    }

    private var grid: some View {
        MarkdownTableLayout(columns: table.header.count) {
            cells(table.header, header: true)
            Rule()
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, cells in
                self.cells(cells, header: false)
                Rule()
            }
        }
    }

    private func cells(_ values: [AttributedString], header: Bool) -> some View {
        ForEach(0..<table.header.count, id: \.self) { index in
            MarkdownInline(value: values.indices.contains(index) ? values[index] : AttributedString())
                .fontWeight(header ? .semibold : .regular)
                .multilineTextAlignment(textAlignment(index))
                .frame(maxWidth: .infinity, alignment: alignment(index))
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                // Fill the row's height so a row's background is one band
                // when its cells wrap to different heights.
                .frame(maxHeight: .infinity, alignment: .top)
                .background(header ? theme.raised : theme.surface)
        }
    }

    private func textAlignment(_ index: Int) -> TextAlignment {
        guard table.alignments.indices.contains(index) else { return .leading }
        switch table.alignments[index] {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private func alignment(_ index: Int) -> Alignment {
        guard table.alignments.indices.contains(index) else { return .leading }
        switch table.alignments[index] {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

/// A file's front matter as a card in the Markdown table's frame: each key,
/// muted, in a column as wide as the longest key and at most a third of
/// the card, then its value, wrapping under itself; a nested map's value
/// is its YAML lines in code type. Rules separate the rows.
struct MarkdownProperties: View {
    @Environment(\.mica) private var theme
    let properties: [MarkdownContent.Property]

    var body: some View {
        MarkdownPropertiesLayout {
            ForEach(Array(properties.enumerated()), id: \.offset) { _, property in
                MarkdownInline(value: property.key)
                    .font(.kit(size: 13))
                    .foregroundStyle(theme.muted)
                if property.raw {
                    MarkdownInline(value: property.value).font(.kit(size: 12, design: .monospaced))
                } else {
                    MarkdownInline(value: property.value)
                }
                Rule()
            }
        }
        .background(theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.border, lineWidth: 1))
    }
}

/// Lays out front matter's rows, each a key, its value, and a rule placed
/// under every row but the last. The key column is as wide as the widest
/// key, up to a third of the width inside the padding. The size depends
/// only on the offered width, as a Markdown table's does.
struct MarkdownPropertiesLayout: Layout {
    static let horizontalPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 7
    static let gap: CGFloat = 12

    struct Row: Equatable {
        var key: CGRect
        var value: CGRect
        var rule: CGRect?
    }

    /// Where each row's key, value, and rule go in a card `width` wide, or
    /// as wide as its widest key and value when nil, for keys and values
    /// whose ideal widths are given and whose heights `height` gives at a
    /// width, by row; `rule` is a rule's height.
    static func rows(width: CGFloat?, keys: [CGFloat], values: [CGFloat], rule: CGFloat,
                     height: (_ row: Int, _ key: Bool, _ width: CGFloat) -> CGFloat) -> (rows: [Row], size: CGSize) {
        let widest = keys.max() ?? 0
        let inset = 2 * horizontalPadding + gap
        let width = width ?? (inset + widest + (values.max() ?? 0))
        let keyWidth = min(widest, max(0, width - inset) / 3)
        let valueWidth = max(0, width - inset - keyWidth)
        var rows: [Row] = []
        var y: CGFloat = 0
        for index in keys.indices {
            let key = height(index, true, keyWidth), value = height(index, false, valueWidth)
            let top = y + verticalPadding
            var row = Row(key: CGRect(x: horizontalPadding, y: top, width: keyWidth, height: key),
                          value: CGRect(x: horizontalPadding + keyWidth + gap, y: top, width: valueWidth, height: value))
            y = top + max(key, value) + verticalPadding
            if index < keys.count - 1 {
                row.rule = CGRect(x: 0, y: y, width: width, height: rule)
                y += rule
            }
            rows.append(row)
        }
        return (rows, CGSize(width: width, height: y))
    }

    func rows(_ subviews: Subviews, width: CGFloat?) -> (rows: [Row], size: CGSize) {
        let count = subviews.count / 3
        return Self.rows(width: width,
                         keys: (0..<count).map { subviews[$0 * 3].sizeThatFits(.unspecified).width },
                         values: (0..<count).map { subviews[$0 * 3 + 1].sizeThatFits(.unspecified).width },
                         rule: count > 1 ? subviews[2].sizeThatFits(ProposedViewSize(width: width, height: nil)).height : 0) {
            subviews[$0 * 3 + ($1 ? 0 : 1)].sizeThatFits(ProposedViewSize(width: $2, height: nil)).height
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        rows(subviews, width: proposal.width.flatMap { $0.isFinite ? $0 : nil }).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placed = rows(subviews, width: bounds.width).rows
        for (index, row) in placed.enumerated() {
            for (offset, frame) in [row.key, row.value].enumerated() {
                subviews[index * 3 + offset].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                                   proposal: ProposedViewSize(width: frame.width, height: frame.height))
            }
            let rule = subviews[index * 3 + 2]
            if let frame = row.rule {
                rule.place(at: CGPoint(x: bounds.minX, y: bounds.minY + frame.minY),
                           proposal: ProposedViewSize(width: frame.width, height: frame.height))
            } else {
                // The last row has no rule under it.
                rule.place(at: CGPoint(x: bounds.minX, y: bounds.maxY), proposal: .zero)
            }
        }
    }
}

/// Padded columns fill the viewport, overflowing only to preserve readable cell widths.
enum MarkdownTableSizing {
    static let minimumColumnWidth: CGFloat = 180

    static func columnWidth(viewport: CGFloat, columns: Int) -> CGFloat {
        max(minimumColumnWidth, viewport / CGFloat(max(1, columns)))
    }
}

/// Lays out a Markdown table's rows, each `columns` cells and then a rule,
/// in equal columns sized by `MarkdownTableSizing` from the offered width:
/// at their narrowest when no width is offered, as in a horizontal scroll
/// view. A row is as tall as its tallest cell, and every cell in it is
/// offered that height.
struct MarkdownTableLayout: Layout {
    let columns: Int

    struct Row {
        var cells: Range<Int>
        var rule: Int?
        var height: CGFloat
        var ruleHeight: CGFloat
    }

    struct Cache {
        var columnWidth: CGFloat?
        var rows: [Row] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

    func columnWidth(_ proposal: ProposedViewSize) -> CGFloat {
        let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 0
        return MarkdownTableSizing.columnWidth(viewport: offered, columns: columns)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = columnWidth(proposal)
        let rows = measure(subviews, columnWidth: width, cache: &cache)
        return CGSize(width: width * CGFloat(max(1, columns)), height: rows.reduce(0) { $0 + $1.height + $1.ruleHeight })
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let width = columnWidth(proposal)
        var y = bounds.minY
        for row in measure(subviews, columnWidth: width, cache: &cache) {
            for (column, index) in row.cells.enumerated() {
                subviews[index].place(at: CGPoint(x: bounds.minX + CGFloat(column) * width, y: y), anchor: .topLeading,
                                      proposal: ProposedViewSize(width: width, height: row.height))
            }
            y += row.height
            if let rule = row.rule {
                subviews[rule].place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                                     proposal: ProposedViewSize(width: width * CGFloat(max(1, columns)), height: row.ruleHeight))
                y += row.ruleHeight
            }
        }
    }

    private func measure(_ subviews: Subviews, columnWidth width: CGFloat, cache: inout Cache) -> [Row] {
        if cache.columnWidth == width { return cache.rows }
        let stride = max(1, columns) + 1
        var rows: [Row] = []
        var start = 0
        while start < subviews.count {
            let cells = start..<min(start + stride - 1, subviews.count)
            let rule = cells.upperBound < subviews.count ? cells.upperBound : nil
            let height = cells.map { subviews[$0].sizeThatFits(ProposedViewSize(width: width, height: nil)).height }.max() ?? 0
            let ruleHeight = rule.map {
                subviews[$0].sizeThatFits(ProposedViewSize(width: width * CGFloat(max(1, columns)), height: nil)).height
            } ?? 0
            rows.append(Row(cells: cells, rule: rule, height: height, ruleHeight: ruleHeight))
            start += stride
        }
        cache = Cache(columnWidth: width, rows: rows)
        return rows
    }
}

/// Whether Markdown code blocks drop their header and copy button, for short
/// details inside a card such as the interaction dock.
private struct CompactCodeBlocksKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    var compactCodeBlocks: Bool {
        get { self[CompactCodeBlocksKey.self] }
        set { self[CompactCodeBlocksKey.self] = newValue }
    }
}

struct CodeBlock: View {
    @Environment(\.mica) private var theme
    @Environment(\.compactCodeBlocks) private var compact
    @Environment(\.fenceWrapPosition) private var position
    let language: String
    let source: String
    /// Whether the card offers Wrap. A diagram's or figure's source shown
    /// because it couldn't be drawn doesn't: it wraps unless it draws with
    /// box-drawing characters.
    let offersWrap: Bool
    private var choice = FenceWrapChoice()

    init(language: String, source: String, offersWrap: Bool = true) {
        self.language = language
        self.source = source
        self.offersWrap = offersWrap
    }

    var body: some View {
        if compact {
            Text(source.hasSuffix("\n") ? String(source.dropLast()) : source)
                .font(.kit(size: 12, design: .monospaced)).foregroundStyle(theme.text).lineSpacing(3)
                .textSelection(.enabled)
                .compactFence()
        } else if UnifiedDiff.isFenceLanguage(language) {
            DiffFence(language: language, source: source)
        } else {
            let card = FenceWrapCard(position: position, language: language, source: source)
            // A tree or diagram keeps its columns until the reader wraps it.
            let wraps = offersWrap ? choice.binding(card, default: !Self.keepsColumns(source)) : .constant(!Self.keepsColumns(source))
            FenceCard(label: language.isEmpty ? "CODE" : language.uppercased(), copy: source, wrap: offersWrap ? wraps : nil) {
                if wraps.wrappedValue {
                    HighlightedCodeText(language: language, source: source, continuationIndent: Self.continuationIndent)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    KitScrollView(.horizontal) {
                        HighlightedCodeText(language: language, source: source).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    /// Columns past a wrapped line's indentation that its rest starts at.
    static let continuationIndent = 2

    /// Whether `source` draws with box-drawing characters, as a tree or an
    /// ASCII diagram does, whose columns wrapping would break: it scrolls
    /// sideways until the reader turns Wrap on.
    static func keepsColumns(_ source: String) -> Bool {
        source.unicodeScalars.contains { (0x2500...0x257F).contains($0.value) }
    }
}

/// The card fenced Markdown blocks are shown in: a label and a copy action
/// above their content, with a Wrap toggle before Copy when given one.
struct FenceCard<Content: View>: View {
    @Environment(\.mica) private var theme
    let label: String
    /// The text the copy action puts on the pasteboard.
    let copy: String
    /// Where the copy action puts it; tests use a private pasteboard.
    var pasteboard: NSPasteboard = .general
    /// Opens the content on its own, offered beside Copy when set.
    var open: (@MainActor () -> Void)? = nil
    /// A control of the content's own, before Open and Copy.
    var accessory: AnyView? = nil
    /// Whether the content wraps its long lines, toggled by a Wrap button
    /// before Copy; nil offers no button.
    var wrap: Binding<Bool>? = nil
    @ViewBuilder let content: Content
    @State private var copied = false

    /// How far the copy button's hit area reaches past its icon and title.
    /// It fills the header's height, and the header's padding gives up the
    /// same space so the button stays where it's drawn.
    static var copyMargin: CGFloat { 8 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                MetaLabel(text: label)
                Spacer()
                if let accessory { accessory }
                if let open {
                    Button("Open", icon: .arrowsOutSimple, size: 10, margin: Self.copyMargin, action: open)
                        .buttonStyle(HoverFillButtonStyle(margin: Self.copyMargin))
                        .font(.kit(size: 10)).foregroundStyle(theme.muted)
                }
                if let wrap {
                    // On keeps the fill and takes the text colour; hovering
                    // an off button fills it but leaves it muted.
                    Button("Wrap", icon: .arrowUDownLeft, size: 10, margin: Self.copyMargin) { wrap.wrappedValue.toggle() }
                        .buttonStyle(HoverFillButtonStyle(margin: Self.copyMargin, selected: wrap.wrappedValue))
                        .font(.kit(size: 10)).foregroundStyle(wrap.wrappedValue ? theme.text : theme.muted)
                        .accessibilityValue(wrap.wrappedValue ? "On" : "Off")
                        .accessibilityAddTraits(wrap.wrappedValue ? .isSelected : [])
                }
                Button(copied ? "Copied" : "Copy", icon: copied ? .check : .copy, size: 10, margin: Self.copyMargin) {
                    pasteboard.clearContents()
                    pasteboard.setString(copy, forType: .string)
                    copied = true
                }.buttonStyle(HoverFillButtonStyle(margin: Self.copyMargin))
                    .font(.kit(size: 10)).foregroundStyle(theme.muted)
            }.padding(.leading, 12).padding(.trailing, 12 - Self.copyMargin).padding(.vertical, 8 - Self.copyMargin)
            Rule()
            content
        }.background(theme.raised).clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.border, lineWidth: 1))
    }
}

/// A fenced block's short, headerless frame inside a card such as the
/// interaction dock.
private struct CompactFence: ViewModifier {
    @Environment(\.mica) private var theme

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.raised, in: RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(theme.border))
    }
}

extension View {
    func compactFence() -> some View { modifier(CompactFence()) }
}

/// Shared native code text for fenced Markdown and expanded tool snippets.
struct HighlightedCodeText: View {
    @Environment(\.mica) private var theme
    @Environment(\.findCodeMarks) private var findMarks
    let language: String
    let source: String
    var fontSize: CGFloat = 12
    /// Columns past a wrapped line's indentation that its rest starts at;
    /// see `CodeTextView`.
    var continuationIndent: Int? = nil
    @State private var spans: [SyntaxSpan] = []
    @State private var highlightRequest: CodeHighlightRequest?
    private var request: CodeHighlightRequest { .init(source: source, language: language) }

    /// Syntax colours, then find marks, drawn over the code.
    private var overlays: [CodeTextView.Overlay] {
        var result: [CodeTextView.Overlay] = []
        if highlightRequest == request {
            for span in spans {
                let fallback: Color = switch span.role {
                case "comment": theme.muted
                case "string", "escape": theme.success
                case "keyword", "keywordType", "function", "type", "builtin": theme.accent
                default: theme.text
                }
                result.append(.init(range: span.range, foreground: NSColor(theme.syntax(span.role, fallback: fallback))))
            }
        }
        for found in findMarks[source] ?? [] {
            switch found.mark {
            case .current:
                result.append(.init(range: found.range, foreground: NSColor(theme.surface), background: NSColor(theme.accent)))
            case .match:
                result.append(.init(range: found.range, background: NSColor(theme.accent.opacity(0.22))))
            }
        }
        return result
    }

    var body: some View {
        // A text view, not `Text`: see `CodeTextView`.
        CodeTextView(source: source, font: Typography.shared.font(size: fontSize, mono: true),
                     color: NSColor(theme.syntax("text", fallback: theme.text)), overlays: overlays,
                     continuationIndent: continuationIndent)
            .task(id: request) {
                let current = request
                do {
                    let result = try await CodeSyntaxHighlighter.shared.spans(for: current)
                    guard !Task.isCancelled else { return }
                    spans = result
                    highlightRequest = current
                } catch {
                    Logger(subsystem: AppIdentity.bundleIdentifier, category: "highlighting")
                        .error("Code highlighting unavailable: \(String(describing: error), privacy: .public)")
                }
            }
    }
}

/// What a rendered Markdown file gives its find bar: changes to either give
/// it again.
private struct FindTarget: Equatable {
    let find: FileFind?
    let version: String?
    static func == (a: Self, b: Self) -> Bool { a.find === b.find && a.version == b.version }
}
