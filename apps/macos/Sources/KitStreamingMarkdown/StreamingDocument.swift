import Foundation
import KitTranscript

/// Append-only Markdown source. Delivery and reading are independent: a host
/// may inspect the exact delivered prefix, or advance it in paced phrases.
public struct StreamingDocument {
    private let links: MarkdownLinks
    private var pending = ""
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
        } else if let space = chunk.lastIndex(where: \.isWhitespace) {
            end = pending.index(after: space)
        } else if let space = pending.prefix(40).firstIndex(where: \.isWhitespace) {
            end = pending.index(after: space)
        } else if pending.prefix(40).count < 40 {
            guard ended else { return }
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
        if !inlineReferences, let separator = tail.range(of: "\n\n", options: .backwards) {
            let prefix = String(tail[..<separator.lowerBound])
            let candidates = MarkdownContent(source: prefix, links: links).blocks
            if candidates.allSatisfy({ block in
                switch block {
                case .paragraph, .heading, .rule: true
                default: false
                }
            }) {
                settled += candidates
                tail.removeSubrange(..<separator.upperBound)
            }
        }
        blocks = settled + MarkdownContent(source: tail, links: links).blocks
    }
}
