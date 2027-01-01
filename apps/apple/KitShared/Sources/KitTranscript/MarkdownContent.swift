import Foundation
import KitFigures
import KitMermaid
import Markdown

/// Native presentation data projected from Swift Markdown's document tree.
public struct MarkdownContent: Sendable {
    public indirect enum Block: Equatable, Sendable {
        case paragraph(AttributedString)
        case heading(Int, AttributedString)
        case code(String, String)
        case mermaid(MermaidDiagram)
        case figure(FigureBlock)
        case quote([Block])
        case callout(Callout)
        case list([Item])
        case table(TableContent)
        case rule
        /// A file's front matter, read as properties. Only
        /// `init(file:)` makes one.
        case properties([Property])
    }

    /// A front matter property as a file's preview shows it: its key, and
    /// its value's text, which for a nested map is its YAML lines.
    public struct Property: Equatable, Sendable {
        public let key: AttributedString
        public let value: AttributedString
        /// Whether the value is YAML lines, shown in a monospaced font.
        public let raw: Bool

        public init(key: AttributedString, value: AttributedString, raw: Bool) {
            self.key = key
            self.value = value
            self.raw = raw
        }
    }

    public struct Item: Equatable, Sendable {
        public let marker: String
        public let blocks: [Block]
        /// Whether a task (`- [x]`) is done, or nil for an item that isn't
        /// a task.
        public var done: Bool? {
            switch marker {
            case Self.doneMarker: true
            case Self.openMarker: false
            default: nil
            }
        }
        static let doneMarker = "☑"
        static let openMarker = "☐"
        /// The 1-based source lines the item spans, with its marker. Where
        /// the item came from, not what it shows, so not compared.
        public var lines: ClosedRange<Int>? = nil

        public init(marker: String, blocks: [Block], lines: ClosedRange<Int>? = nil) {
            self.marker = marker
            self.blocks = blocks
            self.lines = lines
        }

        public static func == (a: Item, b: Item) -> Bool { a.marker == b.marker && a.blocks == b.blocks }
    }

    public struct TableContent: Equatable, Sendable {
        public enum Alignment: Equatable, Sendable { case leading, center, trailing }
        public let alignments: [Alignment]
        public let header: [AttributedString]
        public let rows: [[AttributedString]]

        public init(alignments: [Alignment], header: [AttributedString], rows: [[AttributedString]]) {
            self.alignments = alignments
            self.header = header
            self.rows = rows
        }
    }

    public let blocks: [Block]
    /// The 1-based source lines each of `blocks` spans, including a code
    /// block's fences; nil where unknown.
    public let lines: [ClosedRange<Int>?]

    /// A message's Markdown. Web and mail addresses are links; `links` says
    /// what else is.
    public init(source: String, links: MarkdownLinks) {
        var parsed: [Block] = [], lines: [ClosedRange<Int>?] = []
        for child in Document(parsing: source).children {
            let made = Self.blocks(of: child, links: links)
            parsed += made
            lines += Array(repeating: Self.lines(child.range), count: made.count)
        }
        // A diagram whose fence hasn't closed, as while streaming, shows its source.
        blocks = Self.endsInsideFence(source) ? Self.openingTrailingDiagram(parsed) : parsed
        self.lines = lines
    }

    /// A whole Markdown file, which may open with front matter
    /// (`FrontMatter`). Its properties are the first block, or its source a
    /// yaml code block when they can't be read; empty, it shows nothing.
    /// Either spans lines 1 through the closing fence, and the blocks after
    /// it keep their lines. A message, read by `init(source:)`, never has
    /// front matter.
    public init(file source: String, links: MarkdownLinks) {
        guard let matter = FrontMatter.read(source) else {
            self.init(source: source, links: links)
            return
        }
        let rest = MarkdownContent(source: FrontMatter.blanking(source, through: matter.endLine), links: links)
        let first: [Block]
        switch matter.kind {
        case .properties(let properties):
            first = [.properties(properties.map { property in
                let raw = if case .raw = property.value { true } else { false }
                return Property(key: AttributedString(property.key), value: AttributedString(property.value.shown), raw: raw)
            })]
        case .source: first = [.code("yaml", matter.source + "\n")]
        case .empty: first = []
        }
        self.init(blocks: first + rest.blocks,
                  lines: Array(repeating: 1...matter.endLine, count: first.count) + rest.lines)
    }

    private init(blocks: [Block], lines: [ClosedRange<Int>?]) {
        self.blocks = blocks
        self.lines = lines
    }

    /// The 1-based lines a source range spans. A range ending at the start
    /// of a line ends on the line before.
    public static func lines(_ range: SourceRange?) -> ClosedRange<Int>? {
        guard let range, range.lowerBound.line > 0 else { return nil }
        let start = range.lowerBound.line
        var end = range.upperBound.line
        if range.upperBound.column <= 1 && end > start { end -= 1 }
        return start...max(start, end)
    }

    /// The Mermaid diagrams drawn in these blocks, in order.
    public var diagrams: [MermaidDiagram] {
        Self.diagrams(in: blocks)
    }

    private static func diagrams(in blocks: [Block]) -> [MermaidDiagram] {
        blocks.flatMap { block -> [MermaidDiagram] in
            switch block {
            case .mermaid(let diagram): [diagram]
            case .quote(let children): diagrams(in: children)
            case .callout(let callout): diagrams(in: callout.blocks)
            case .list(let items): items.flatMap { diagrams(in: $0.blocks) }
            default: []
            }
        }
    }

    /// blocks with the last one, when it is or ends in a diagram, shown as source.
    private static func openingTrailingDiagram(_ blocks: [Block]) -> [Block] {
        guard let last = blocks.last else { return blocks }
        let open: Block
        switch last {
        case .mermaid(let diagram): open = .code("mermaid", diagram.source)
        case .figure(let figure): open = .code(figure.name, figure.source)
        case .quote(let children): open = .quote(openingTrailingDiagram(children))
        case .callout(let callout):
            open = .callout(Callout(kind: callout.kind, title: callout.title, blocks: openingTrailingDiagram(callout.blocks)))
        case .list(let items):
            guard let item = items.last else { return blocks }
            open = .list(Array(items.dropLast()) + [Item(marker: item.marker, blocks: openingTrailingDiagram(item.blocks), lines: item.lines)])
        default: return blocks
        }
        return Array(blocks.dropLast()) + [open]
    }

    /// Whether source ends inside an unclosed code fence, as streaming output
    /// does before the fence closes. A fence closes on a line of at least as
    /// many of its own characters and nothing else. The terminal client
    /// decides the same way.
    public static func endsInsideFence(_ source: String) -> Bool {
        var open: Substring = ""
        // Split on line feeds alone: Swift reads `\r\n` as one character.
        for text in source.components(separatedBy: "\n") {
            let line = Substring(text)
            let run = fenceRun(line)
            let info = line.range(of: run).map { line[$0.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            if open.isEmpty {
                // A backtick fence's info string can't contain backticks.
                if !run.isEmpty && !(run.hasPrefix("`") && info.contains("`")) { open = run }
            } else if !run.isEmpty && run.first == open.first && run.count >= open.count && info.isEmpty {
                open = ""
            }
        }
        return !open.isEmpty
    }

    /// The run of three or more backticks or tildes opening line, after any
    /// quote and list markers, or empty.
    private static func fenceRun(_ line: Substring) -> Substring {
        var rest = line.drop { $0 == " " || $0 == "\t" }
        while rest.hasPrefix(">") {
            rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" }
        }
        for marker in ["- ", "* ", "+ "] where rest.hasPrefix(marker) {
            rest = rest.dropFirst(2).drop { $0 == " " || $0 == "\t" }
        }
        let digits = rest.drop { $0.isASCII && $0.isNumber }
        if digits.count < rest.count && (digits.hasPrefix(". ") || digits.hasPrefix(") ")) {
            rest = digits.dropFirst(2).drop { $0 == " " || $0 == "\t" }
        }
        guard let character = rest.first, character == "`" || character == "~" else { return "" }
        let run = rest.prefix { $0 == character }
        return run.count >= 3 ? run : ""
    }

    private static func blocks(in parent: any Markup, links: MarkdownLinks) -> [Block] {
        parent.children.flatMap { blocks(of: $0, links: links) }
    }

    private static func blocks(of node: any Markup, links: MarkdownLinks) -> [Block] {
        switch node {
        case let value as Paragraph: return [.paragraph(text(value, links: links))]
        case let value as Heading: return [.heading(value.level, text(value, links: links))]
        case let value as Markdown.CodeBlock:
            // swift-markdown's language is the whole info string; the
            // terminal client reads its first word as the language, too.
            let info = value.language ?? ""
            let language = info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
            if Mermaid.isMermaid(language) { return [.mermaid(MermaidDiagram(source: value.code))] }
            if KitFigures.Figure.isFigure(info) { return [.figure(FigureBlock(info: info, source: value.code))] }
            return [.code(language, value.code)]
        case let value as BlockQuote:
            if let callout = callout(value, links: links) { return [.callout(callout)] }
            return [.quote(blocks(in: value, links: links))]
        case let value as OrderedList:
            return [.list(value.listItems.enumerated().map { offset, item in
                Item(marker: "\(value.startIndex + UInt(offset)).", blocks: blocks(in: item, links: links), lines: lines(item.range))
            })]
        case let value as UnorderedList:
            return [.list(value.listItems.map { item in
                var blocks = blocks(in: item, links: links)
                let marker: String
                switch item.checkbox {
                case .checked?: marker = Item.doneMarker
                case .unchecked?: marker = Item.openMarker
                case nil: marker = isQuoted(item) ? takeTaskMarker(&blocks) ?? "•" : "•"
                }
                return Item(marker: marker, blocks: blocks, lines: lines(item.range))
            })]
        case let value as Markdown.Table:
            return [.table(TableContent(
                alignments: value.columnAlignments.map { alignment in
                    switch alignment {
                    case .center?: return .center
                    case .right?: return .trailing
                    default: return .leading
                    }
                },
                header: value.head.cells.map { text($0, links: links) },
                rows: value.body.rows.map { $0.cells.map { text($0, links: links) } }
            ))]
        case is ThematicBreak: return [.rule]
        case let value as HTMLBlock: return [.code("html", value.rawHTML)]
        default: return blocks(in: node, links: links)
        }
    }

    private static func isQuoted(_ node: any Markup) -> Bool {
        var parent = node.parent
        while let value = parent {
            if value is BlockQuote { return true }
            parent = value.parent
        }
        return false
    }

    /// Takes the `[x]` or `[ ]` off an item's first paragraph, returning the
    /// task's marker. cmark looks for a task only where its line starts, so
    /// it leaves the box of one behind a quote's `>` in the text.
    private static func takeTaskMarker(_ blocks: inout [Block]) -> String? {
        guard case .paragraph(var text)? = blocks.first else { return nil }
        let marker: String
        switch String(text.characters.prefix(4)) {
        case "[x] ", "[X] ": marker = Item.doneMarker
        case "[ ] ": marker = Item.openMarker
        default: return nil
        }
        text.removeSubrange(text.startIndex..<text.index(text.startIndex, offsetByCharacters: 4))
        blocks[0] = .paragraph(text)
        return marker
    }

    /// A GitHub alert: a quote whose first line is `[!KIND]`, optionally
    /// followed by a title, read as the terminal client reads it. The marker
    /// line is removed from the alert's first paragraph.
    private static func callout(_ quote: BlockQuote, links: MarkdownLinks) -> Callout? {
        guard let paragraph = quote.child(at: 0) as? Paragraph else { return nil }
        let inlines = Array(paragraph.inlineChildren)
        let lineEnd = inlines.firstIndex { $0 is SoftBreak || $0 is LineBreak } ?? inlines.endIndex
        let firstLine = inlines[..<lineEnd].map { ($0 as? Markdown.Text)?.string ?? $0.format() }.joined()
        guard let marker = Callout.marker(firstLine) else { return nil }
        let rest = inlines.dropFirst(lineEnd + 1)
        var body: [Block] = []
        if !rest.isEmpty {
            body.append(.paragraph(links.text(rest.reduce(into: AttributedString()) {
                $0 += inline($1, links: links, after: $0.characters.last)
            })))
        }
        for child in quote.children.dropFirst() { body += blocks(of: child, links: links) }
        return Callout(kind: marker.kind, title: marker.title, blocks: body)
    }

    /// A block's inline text, with the links `links` finds in it once the
    /// whole block is joined: the parser splits text such as Kit's
    /// `#[session:<id>]` at its brackets.
    private static func text(_ node: any Markup, links: MarkdownLinks) -> AttributedString {
        links.text(inline(node, links: links))
    }

    /// A node's inline text. Bare web addresses in it are links, as GitHub
    /// links them, except in a link's own text (`autolinks` false there).
    /// `previous` is the character shown before the node, which decides
    /// whether an address at its start can be one.
    private static func inline(_ node: any Markup, links: MarkdownLinks, autolinks: Bool = true,
                               after previous: Character? = nil) -> AttributedString {
        switch node {
        case let value as Markdown.Text:
            return (autolinks ? WebAutolinks.linked(value.string, after: previous) : nil) ?? AttributedString(value.string)
        case let value as InlineCode:
            var text = AttributedString(value.code)
            text.inlinePresentationIntent = .code
            // A code span the app links, such as a file path (ADR 0050).
            if let url = links.code(value.code) { text.link = url }
            return text
        case is SoftBreak: return AttributedString(" ")
        case is LineBreak: return AttributedString("\n")
        case let value as InlineHTML: return AttributedString(value.rawHTML)
        case let value as Markdown.Image:
            return AttributedString("[Image: \(value.plainText)]")
        default: break
        }
        let autolinks = autolinks && !(node is Markdown.Link)
        // Text just inside emphasis follows its `*`, `_`, or `~` delimiter.
        let opening: Character? = node is Strong || node is Emphasis || node is Strikethrough ? "*" : previous
        var text = AttributedString()
        for child in node.children {
            text += inline(child, links: links, autolinks: autolinks, after: text.characters.last ?? opening)
        }
        let intent: InlinePresentationIntent?
        switch node {
        case is Strong: intent = .stronglyEmphasized
        case is Emphasis: intent = .emphasized
        case is Strikethrough: intent = .strikethrough
        default: intent = nil
        }
        if let intent {
            for run in Array(text.runs) {
                text[run.range].inlinePresentationIntent = (run.inlinePresentationIntent ?? []).union(intent)
            }
        }
        if let link = node as? Markdown.Link, let destination = link.destination {
            if let url = URL(string: destination), let scheme = url.scheme?.lowercased(),
               ["https", "http", "mailto"].contains(scheme) {
                text.link = url
            } else if let url = links.destination(destination) {
                text.link = url
            }
        }
        return text
    }
}

/// A fenced figure (ADR 0054): its info string and body. It's parsed the
/// first time it's shown, and the result is kept by fence, so reparsing a
/// streaming message doesn't parse it again.
public struct FigureBlock: Equatable, Sendable {
    public let info: String
    public let source: String

    public init(info: String, source: String) {
        self.info = info
        self.source = source
    }

    /// The figure both clients draw, or why it isn't drawn.
    public var figure: Result<KitFigures.Figure, KitFigures.NotDrawn> {
        FigureParses.shared.figure(info: info, body: source)
    }

    /// The figure's kind, as its fence names it.
    public var name: String {
        info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
    }

    /// The whole fence, as it was written.
    public var fenced: String { "```\(info)\n\(source.hasSuffix("\n") ? source : source + "\n")```" }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.info == rhs.info && lhs.source == rhs.source }
}

/// A GitHub alert (`> [!WARNING]`): its kind, the title after its marker,
/// and the blocks under it.
public struct Callout: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case note, tip, important, warning, caution
        /// The kind as a callout's header names it.
        public var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    }
    public let kind: Kind
    public let title: String
    public let blocks: [MarkdownContent.Block]

    public init(kind: Kind, title: String, blocks: [MarkdownContent.Block]) {
        self.kind = kind
        self.title = title
        self.blocks = blocks
    }

    /// The kind and title a quote's first line marks, as `[!KIND] title`.
    public static func marker(_ line: String) -> (kind: Kind, title: String)? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("[!"), let end = text.firstIndex(of: "]"),
              let kind = Kind(rawValue: text[text.index(text.startIndex, offsetBy: 2)..<end].lowercased()) else { return nil }
        let rest = text[text.index(after: end)...]
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        return (kind, rest.trimmingCharacters(in: .whitespaces))
    }
}

/// Recently shown figures by fence. A figure depends only on its info
/// string and body, so one is shared by every message and theme that shows it.
public final class FigureParses: Sendable {
    public static let shared = FigureParses()
    private final class Entry: NSObject, Sendable {
        public let figure: Result<KitFigures.Figure, KitFigures.NotDrawn>
        public init(_ figure: Result<KitFigures.Figure, KitFigures.NotDrawn>) { self.figure = figure }
    }
    // NSCache is thread-safe.
    nonisolated(unsafe) private let entries = NSCache<NSString, Entry>()

    private init() {
        entries.countLimit = 128
    }

    public func figure(info: String, body: String) -> Result<KitFigures.Figure, KitFigures.NotDrawn> {
        // A line feed can't be part of an info string, so it separates the two.
        let key = "\(info)\n\(body)" as NSString
        if let entry = entries.object(forKey: key) { return entry.figure }
        let figure = KitFigures.Figure.parse(info: info, body: body)
        entries.setObject(Entry(figure), forKey: key)
        return figure
    }
}

/// A fenced Mermaid diagram (ADR 0046). It's read the first time it's
/// shown, and what's read is kept by source, so reparsing a streaming
/// message or copying its text doesn't read it again.
public struct MermaidDiagram: Equatable, Sendable {
    public let source: String

    public init(source: String) {
        self.source = source
    }

    /// The diagram the source holds, which the apps lay out as a graphic
    /// (ADR 0092), or why it isn't drawn. Reading one is cheap and bounded by
    /// the parser's limits; laying it out is the cache's job.
    public var graph: Result<GraphDiagram, KitMermaid.NotDrawn> {
        MermaidReads.shared.graph(for: source)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source }
}

/// Recently shown diagrams by source, as read. What's read depends only on
/// the source, so it's shared by every message and theme that shows it.
final class MermaidReads: Sendable {
    static let shared = MermaidReads()

    private final class GraphEntry: NSObject, Sendable {
        let graph: Result<GraphDiagram, KitMermaid.NotDrawn>
        init(_ graph: Result<GraphDiagram, KitMermaid.NotDrawn>) { self.graph = graph }
    }
    // NSCache is thread-safe.
    nonisolated(unsafe) private let graphs = NSCache<NSString, GraphEntry>()

    private init() {
        graphs.countLimit = 64
    }

    /// The diagram source holds, or why it isn't drawn.
    func graph(for source: String) -> Result<GraphDiagram, KitMermaid.NotDrawn> {
        let key = source as NSString
        if let entry = graphs.object(forKey: key) { return entry.graph }
        let graph = GraphDiagram.read(source)
        graphs.setObject(GraphEntry(graph), forKey: key, cost: source.utf8.count)
        return graph
    }
}

/// Avoid reparsing unchanged transcripts during scroll geometry and theme
/// updates. A cache reads every source with the same links.
@MainActor
public final class MarkdownContentCache {
    private let links: MarkdownLinks
    private final class Entry: NSObject {
        public let content: MarkdownContent
        public init(_ content: MarkdownContent) { self.content = content }
    }
    private let entries = NSCache<NSString, Entry>()
    private let files = NSCache<NSString, Entry>()

    public init(links: MarkdownLinks) {
        self.links = links
        entries.countLimit = 64
        entries.totalCostLimit = 8 * 1024 * 1024
        files.countLimit = 8
        files.totalCostLimit = 8 * 1024 * 1024
    }

    public func content(for source: String) -> MarkdownContent {
        let key = source as NSString
        if let entry = entries.object(forKey: key) { return entry.content }
        let content = MarkdownContent(source: source, links: links)
        entries.setObject(Entry(content), forKey: key, cost: source.utf8.count)
        return content
    }

    /// A whole file's content, read with its front matter (`init(file:)`).
    public func content(forFile source: String) -> MarkdownContent {
        if let entry = files.object(forKey: source as NSString) { return entry.content }
        let content = MarkdownContent(file: source, links: links)
        files.setObject(Entry(content), forKey: source as NSString, cost: source.utf8.count)
        return content
    }
}
