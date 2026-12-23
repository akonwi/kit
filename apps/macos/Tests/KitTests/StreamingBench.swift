import Darwin
import Foundation
import KitTranscript
import Testing
@_spi(Testing) import KitStreamingMarkdown

/// Streaming engine benchmark; runs only with KIT_PERF_STREAM set.
/// Compares the settled/tail parser with reparsing the whole visible prefix.
@MainActor struct StreamingBench {
    static let fixtures = ["short", "long", "table-heavy", "huge"]

    static func source(_ fixture: String) -> String {
        switch fixture {
        case "table-heavy":
            return "## Results\n\n" + String(repeating: "Here is a table with several rows of numbers.\n\n| Name | Value | Note |\n| --- | --- | --- |\n", count: 8)
                + (0..<40).map { "| row \($0) | \($0 * 7) | A note that is long enough to wrap in a narrow reading column |\n" }.joined()
                + "\nAfter the table, a closing paragraph with **bold** and `code`.\n"
        case "huge":
            return (0..<48).map { TranscriptReply.section($0) }.joined()
        case "long":
            return (0..<8).map { TranscriptReply.section($0) }.joined()
        default:
            return "## Overview\n\nThis reply explains the change in some detail, with `inline code`, **strong** text and a [link](https://example.com).\n\n"
                + String(repeating: "A paragraph of prose that wraps across several lines in the reading column. ", count: 3) + "\n"
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KIT_PERF_STREAM"] == "1"))
    func streamingAgainstFullReparse() {
        for fixture in Self.fixtures {
            let source = Self.source(fixture)
            let before = Self.footprint()
            let stream = MarkdownStream(links: .web)
            stream.pause()
            var remaining = source[...]
            var beats: [Double] = [], naive: [Double] = [], parses = 0, peakBlocks = 0
            var visible = ""
            while !remaining.isEmpty {
                let chunk = remaining.prefix(40)
                remaining = remaining[chunk.endIndex...]
                stream.append(String(chunk))
                var changed = false
                stream.onParse = { _ in changed = true }
                let start = ContinuousClock.now
                stream.reveal(step: false)
                beats.append(Self.ms(start.duration(to: .now)))
                if changed { parses += 1 }
                visible = String(stream.document.source.prefix(stream.document.visibleCount))
                let naiveStart = ContinuousClock.now
                _ = MarkdownContent(source: visible, links: .web).blocks
                naive.append(Self.ms(naiveStart.duration(to: .now)))
                peakBlocks = max(peakBlocks, stream.document.preview.blocks.count)
            }
            stream.finish()
            while !stream.finished {
                let start = ContinuousClock.now
                stream.reveal(step: false)
                beats.append(Self.ms(start.duration(to: .now)))
            }
            let after = Self.footprint()
            print("STREAM \(fixture) chars=\(source.count) beats=\(beats.count) parses=\(parses) peakBlocks=\(peakBlocks) "
                + "total=\(Self.summary(beats, .total)) naiveTotal=\(Self.summary(naive, .total)) "
                + "median=\(Self.summary(beats, .median)) p95=\(Self.summary(beats, .percentile)) max=\(String(format: "%.2f", beats.max() ?? 0)) "
                + "naiveMedian=\(Self.summary(naive, .median)) naiveP95=\(Self.summary(naive, .percentile)) "
                + "footprintMB=\(String(format: "%+.1f", (after ?? 0) - (before ?? 0))) us")
            #expect(stream.document.preview.blocks == MarkdownContent(source: source, links: .web).blocks)
        }
    }

    enum Stat { case total, median, percentile }
    static func summary(_ values: [Double], _ stat: Stat) -> String {
        let sorted = values.sorted()
        switch stat {
        case .total: return String(format: "%.2f", values.reduce(0, +))
        case .median: return String(format: "%.2f", sorted.isEmpty ? 0 : sorted[sorted.count / 2])
        case .percentile: return String(format: "%.2f", sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)])
        }
    }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    /// The process's resident size, as a rough memory signal.
    static func footprint() -> Double? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : nil
    }
}

/// Long-form replies for benchmarks, one section per index.
enum TranscriptReply {
    static func section(_ index: Int) -> String {
        "## Section \(index)\n\n"
            + String(repeating: "A paragraph of prose that wraps across several lines in the reading column, describing what changed and why it matters. ", count: 4) + "\n\n"
            + (0..<3).map { "- Point \($0) about the design, with `code` and **emphasis**\n" }.joined() + "\n"
            + "```swift\n" + String(repeating: "    let value\(index) = compute(\"page\", 304) // measure -> x != y && z >= 0\n", count: 8) + "```\n\n"
    }
}
