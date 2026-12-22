import KitTranscript
import SwiftUI

struct AssistantDraftRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mica) private var theme
    let draft: PacedAssistantDraft

    var body: some View {
        Group {
            if !reduceMotion, let start = draft.fades.latest {
                // Finite schedule: no display ticks while waiting for more text.
                TimelineView(.explicit((0...draft.fades.frames).map { start.addingTimeInterval(Double($0) / 60) })) { tick in
                    MarkdownBlocks(blocks: draft.fades.paint(draft.blocks, at: tick.date, color: theme.text))
                }
            } else {
                MarkdownBlocks(blocks: draft.blocks)
            }
        }
        .font(.kit(size: 14))
        .textSelection(.disabled)
        .allowsHitTesting(false)
    }
}

/// Only append-only changes to displayed characters can animate. Markdown
/// reinterpretation settles that block rather than dimming earlier words.
struct DraftFades {
    private struct Run {
        let block: Int
        let range: Range<Int>
        let start: Date
    }
    private var runs: [Run] = []
    private var duration = 0.18
    private var initialOpacity = 0.12
    var frames: Int { Int(ceil(duration * 60)) + 1 }

    mutating func configure(_ settings: StreamingSettings) {
        duration = settings.fadeMS / 1000
        initialOpacity = settings.opacity / 100
        if duration == 0 || initialOpacity == 1 { runs = [] }
    }
    var latest: Date? { runs.last?.start }

    mutating func append(_ block: MarkdownContent.Block, at index: Int,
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

    func paint(_ blocks: [MarkdownContent.Block], at date: Date, color: Color) -> [MarkdownContent.Block] {
        var result = blocks
        for run in runs {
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
