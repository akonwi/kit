import Foundation
import KitTranscript
import KitFigures

/// Append-only Markdown source. Delivery and reading are independent: a host
/// may inspect the exact delivered prefix, or advance it in paced phrases.
public struct StreamingDocument {
    private let links: MarkdownLinks
    private var pending = ""
    var hasPending: Bool { !pending.isEmpty }
    private var tail = ""
    private var settled: [MarkdownContent.Block] = []
    private var inlineReferences = false
    private var beat = 0
    public private(set) var source = ""
    public private(set) var visibleCount = 0
    public private(set) var blocks: [MarkdownContent.Block] = []
    public private(set) var ended = false
    public var finished: Bool { ended && pending.isEmpty }

    public init(links: MarkdownLinks) { self.links = links }

    public mutating func append(_ delta: String, final: Bool = false) {
        guard !ended else { return }
        pending += delta
        source += delta
        ended = final
        if finished { blocks = MarkdownContent(source: source, links: links).blocks }
    }

    /// A step shows raw delivery boundaries, including unfinished words.
    public mutating func reveal(phraseSize: Int, acceleration: Int, step: Bool = false) {
        guard !pending.isEmpty else { return }
        if ended { beat += 1 }
        let budget = max(1, phraseSize) + beat * max(0, acceleration)
        let chunk = pending.prefix(budget)
        var end = chunk.endIndex
        if step || (ended && end == pending.endIndex) {
            end = pending.endIndex
        } else if chunk.endIndex == pending.endIndex, let last = chunk.last, ".,!?;:…。！？、，；：".contains(last) {
            end = pending.endIndex
        } else if let space = chunk.lastIndex(where: \.isWhitespace) {
            end = pending.index(after: space)
        } else if let space = pending.prefix(40).firstIndex(where: \.isWhitespace) {
            end = pending.index(after: space)
        } else if pending.prefix(40).count < 40 {
            guard ended || pending.last.map({ ".,!?;:…。！？、，；：".contains($0) }) == true else { return }
            end = pending.endIndex
        }
        let addition = String(pending[..<end])
        pending.removeSubrange(..<end)
        visibleCount += addition.count
        if finished {
            // References, list tightness and fence closure can change earlier blocks.
            blocks = MarkdownContent(source: source, links: links).blocks
            visibleCount = source.count
            return
        }
        tail += addition
        // A later definition can resolve an earlier label. Keep that document
        // together; don't assume a blank line closes a list, fence or quote.
        if addition.contains("["), !inlineReferences {
            inlineReferences = true
            tail = String(source.prefix(visibleCount))
            settled.removeAll()
        }
        if !inlineReferences, !MarkdownContent.endsInsideFence(tail),
           let separator = tail.range(of: "\n\n", options: .backwards) {
            let prefix = String(tail[..<separator.lowerBound])
            let candidates = MarkdownContent(source: prefix, links: links).blocks
            if Self.settles(candidates, before: String(tail[separator.upperBound...])) {
                settled += candidates
                tail.removeSubrange(..<separator.upperBound)
            }
        }
        blocks = settled + MarkdownContent(source: tail, links: links).blocks
    }

    /// Whether the next lines clearly start a new block, so parsing them alone
    /// gives the same document as parsing the whole tail. A paragraph, list,
    /// quote, table or callout can continue, and an open fence needs its
    /// context; closed fences, headings and rules settle.
    static func settles(_ candidates: [MarkdownContent.Block], before rest: String) -> Bool {
        guard let last = candidates.last else { return true }
        switch last {
        case .heading, .code, .mermaid, .figure, .rule: break
        case .paragraph, .quote, .list, .table, .callout, .properties: return false
        }
        guard let next = rest.split(whereSeparator: \.isNewline).first else { return true }
        let line = next.drop(while: { $0 == " " || $0 == "\t" })
        guard !line.isEmpty else { return true }
        if line.hasPrefix(">") || line.hasPrefix("|") { return false }
        // A setext underline, fence, list marker, definition or indented line
        // can continue or reinterpret the block above it.
        if line.allSatisfy({ $0 == "=" || $0 == "-" }) { return false }
        if line.hasPrefix("```") || line.hasPrefix("~~~") { return false }
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") { return false }
        if let first = line.first, first.isNumber, line.contains(". ") || line.contains(") ") { return false }
        if line.hasPrefix("[") && line.contains("]:") { return false }
        if line.hasPrefix("\t") || line.hasPrefix("    ") { return false }
        return true
    }

    /// Use the figure kind until the opening line supplies a complete title.
    public var figureLabel: String {
        for line in tail.split(whereSeparator: \.isNewline).reversed() {
            guard let match = line.firstMatch(of: /^(?:[ \t>]|[-+*] |[0-9]+[.)] )*(?:`{3,}|~{3,})[ \t]*(.+)$/),
                  Figure.isFigure(String(match.1)) else { continue }
            if let title = match.1.firstMatch(of: /\stitle="([^"]+)"/) {
                return title.1.uppercased()
            }
            return FigureBlock(info: String(match.1), source: "").name.uppercased()
        }
        return "FIGURE"
    }

    public enum Pending: Equatable { case marker, diagram, figure }

    /// Keep the parser output intact for comparison. Only the display copy
    /// suppresses unfinished rich fences, including those in containers.
    public var preview: (blocks: [MarkdownContent.Block], pending: Pending?) {
        guard !finished else { return (blocks, nil) }
        let line = tail[(tail.lastIndex(where: \.isNewline).map { tail.index(after: $0) } ?? tail.startIndex)...]
        let trimmed = line.drop(while: { $0.isWhitespace || $0 == ">" })
        let marker = trimmed.first
        if (marker == "`" || marker == "~"), trimmed.count < 3,
           trimmed.allSatisfy({ $0 == marker }), !MarkdownContent.endsInsideFence(tail) {
            return (settled + MarkdownContent(source: String(tail.dropLast(line.count)), links: links).blocks, .marker)
        }
        guard MarkdownContent.endsInsideFence(tail) else { return (blocks, nil) }
        var copy = blocks
        let pending = Self.hideTrailingCode(&copy)
        return (copy, pending)
    }

    private static func hideTrailingCode(_ blocks: inout [MarkdownContent.Block]) -> Pending? {
        guard let last = blocks.last else { return nil }
        let index = blocks.count - 1
        switch last {
        case .code(let language, let body):
            let kind: Pending
            if language.lowercased() == "mermaid" { kind = .diagram }
            else if Figure.isFigure(language) { kind = .figure }
            else if body.isEmpty && (language.isEmpty || "mermaid".hasPrefix(language.lowercased())
                || Figure.kinds.contains(where: { $0.hasPrefix(language) })) { kind = .marker }
            else { return nil }
            blocks.removeLast()
            return kind
        case .quote(var children):
            guard let kind = hideTrailingCode(&children) else { return nil }
            if children.isEmpty { blocks.removeLast() } else { blocks[index] = .quote(children) }
            return kind
        case .callout(let callout):
            var children = callout.blocks
            guard let kind = hideTrailingCode(&children) else { return nil }
            blocks[index] = .callout(.init(kind: callout.kind, title: callout.title, blocks: children))
            return kind
        case .list(var items):
            guard let item = items.popLast() else { return nil }
            var children = item.blocks
            guard let kind = hideTrailingCode(&children) else { return nil }
            if !children.isEmpty { items.append(.init(marker: item.marker, blocks: children, lines: item.lines)) }
            if items.isEmpty { blocks.removeLast() } else { blocks[index] = .list(items) }
            return kind
        default: return nil
        }
    }
}
