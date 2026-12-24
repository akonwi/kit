import KitTranscript
import SwiftUI

/// Only append-only changes to displayed characters can animate. Markdown
/// reinterpretation settles that block rather than dimming earlier words.
@_spi(Testing) public struct DraftFades {
    public init() {}
    private struct Run {
        let block: Int
        let range: Range<Int>
        let start: Date
    }
    private var runs: [Run] = []
    private var duration = 0.18
    private var initialOpacity = 0.12
    public var frames: Int { Int(ceil(duration * 60)) + 1 }

    public mutating func configure(duration: Double, initialOpacity: Double) {
        self.duration = duration
        self.initialOpacity = initialOpacity
        if duration == 0 || initialOpacity == 1 { runs = [] }
    }
    public var latest: Date? { runs.last?.start }

    public mutating func append(_ block: MarkdownContent.Block, at index: Int,
                         replacing old: MarkdownContent.Block?, date: Date) {
        guard duration > 0, initialOpacity < 1 else { return }
        runs.removeAll { date.timeIntervalSince($0.start) >= duration }
        let previous = old.map(Self.text) ?? ""
        let current = Self.text(block)
        guard current.hasPrefix(previous) else {
            runs.removeAll { $0.block == index }
            return
        }
        if current != previous {
            runs.append(Run(block: index, range: previous.count..<current.count, start: date))
        }
    }

    private static func text(_ block: MarkdownContent.Block) -> String {
        switch block {
        case .heading(_, let value), .paragraph(let value): String(value.characters)
        default: ""
        }
    }

    public func paint(_ blocks: [MarkdownContent.Block], at date: Date, color: Color) -> [MarkdownContent.Block] {
        var result = blocks
        for run in runs where result.indices.contains(run.block) {
            let progress = max(0, date.timeIntervalSince(run.start) / duration)
            guard progress < 1 else { continue }
            func painted(_ text: AttributedString) -> AttributedString {
                var value = text
                let start = value.characters.index(value.startIndex, offsetBy: run.range.lowerBound)
                let end = value.characters.index(start, offsetBy: run.range.count)
                value[start..<end].foregroundColor = color.opacity(1 - (1 - initialOpacity) * (1 - progress) * (1 - progress))
                return value
            }
            switch result[run.block] {
            case .paragraph(let text): result[run.block] = .paragraph(painted(text))
            case .heading(let level, let text): result[run.block] = .heading(level, painted(text))
            default: break
            }
        }
        return result
    }
}
