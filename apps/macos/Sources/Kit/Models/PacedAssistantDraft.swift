import KitPresentation
import Foundation
import OSLog

extension PacedAssistantDraft {
    static let phraseInterval: Duration = .milliseconds(75)
    private static let tracing = ProcessInfo.processInfo.environment["KIT_TRACE_ASSISTANT_DRAFT"] == "1"
    private static let log = Logger(subsystem: "com.akonwi.kit.transcript", category: "draft")

    static func traceRow() { if tracing { log.notice("coordinator received draft row") } }

    /// Fast bursts catch up at word boundaries. A pathological unbroken token
    /// is capped at grapheme boundaries rather than stalling indefinitely.
    static func revealCount(in pending: Substring, preferred: Int = 16) -> Int {
        // A delta ending in a hyphen or apostrophe can still be mid-word.
        let stops = ".,!?;:…。！？、，；："
        let chunk = pending.prefix(preferred)
        if chunk.endIndex == pending.endIndex {
            if chunk.last.map({ $0.isWhitespace || stops.contains($0) }) == true { return chunk.count }
            // Do not reveal a word or combining sequence while still arriving.
            guard let ending = chunk.lastIndex(where: \.isWhitespace) else { return 0 }
            return chunk.distance(from: chunk.startIndex, to: chunk.index(after: ending))
        }
        if let ending = chunk.lastIndex(where: \.isWhitespace) {
            return chunk.distance(from: chunk.startIndex, to: chunk.index(after: ending))
        }
        // Allow one long word through intact, but bound unbroken runs.
        let token = pending.prefix(40)
        if let ending = token.firstIndex(where: \.isWhitespace) {
            return token.distance(from: token.startIndex, to: token.index(after: ending))
        }
        return token.count == 40 || token.last.map({ stops.contains($0) }) == true ? token.count : 0
    }
}
