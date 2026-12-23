import KitStreamingMarkdown
import Foundation
import KitTranscript
import Observation
import OSLog

/// Presentation only. A completed reply always comes from the real transcript.
@MainActor @Observable final class PacedAssistantDraft {
    static let phraseInterval: Duration = .milliseconds(75)
    private static let tracing = ProcessInfo.processInfo.environment["KIT_TRACE_ASSISTANT_DRAFT"] == "1"
    private static let log = Logger(subsystem: "com.akonwi.kit.transcript", category: "draft")

    static func traceRow() { if tracing { log.notice("coordinator received draft row") } }

    private(set) var finishing = false
    private(set) var id: String?
    private(set) var stream = MarkdownStream(links: .kit)
    @ObservationIgnored private var generation: String?
    @ObservationIgnored private var messageID: String?

    func reset() {
        guard messageID != nil else { return }
        stream.pause()
        stream = MarkdownStream(links: .kit)
        id = nil
        generation = nil
        messageID = nil
        finishing = false
    }

    func skipCompletion() {
        if finishing { reset() }
    }

    /// Session projections deliver snapshots, not deltas. Never append a
    /// replacement to stale text. A corrected snapshot starts a fresh stream.
    func receive(_ draft: AssistantDraft?, generation: String?) {
        guard let draft else { reset(); return }
        if self.generation != generation || messageID != draft.id || finishing || !draft.text.hasPrefix(stream.document.source) {
            reset()
            self.generation = generation
            messageID = draft.id
            stream.onParse = { [weak self] _ in
                guard let self, id == nil else { return }
                id = messageID
            }
        }
        appendSnapshot(draft.text)
        // A brief progress note can be replaced by a tool before the first tick.
        if id == nil {
            stream.reveal(step: false)
            if !stream.document.preview.blocks.isEmpty || stream.document.preview.pending != nil { id = draft.id }
        }
    }

    private func appendSnapshot(_ source: String) {
        let previous = stream.document.source
        guard source.utf8.count > previous.utf8.count else { return }
        stream.append(String(source.dropFirst(previous.count)))
    }

    func complete(_ message: TranscriptMessage?, generation: String?) {
        guard let id, self.generation == generation, let message, message.id == id,
              message.role == "assistant", message.text.hasPrefix(stream.document.source) else { reset(); return }
        guard !finishing else {
            if message.text != stream.document.source { reset() }
            return
        }
        // A reconnect can deliver an entire document at once. Don't make
        // readers wait through a replay of an arbitrarily large backlog.
        guard message.text.count - stream.document.visibleCount <= 8_000 else { reset(); return }
        appendSnapshot(message.text)
        finishing = true
        stream.onFinish = { [weak self] in self?.reset() }
        stream.finish()
    }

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
