import KitClient
import KitStreamingMarkdown
import Observation

/// One live reply per session, kept separate from the server transcript.
@MainActor @Observable public final class PacedAssistantDraft {
    public init() {}

    public private(set) var finishing = false
    public private(set) var id: String?
    public private(set) var stream = MarkdownStream(links: .kit)
    @ObservationIgnored private var generation: String?
    @ObservationIgnored private var messageID: String?

    public func reset() {
        guard messageID != nil else { return }
        stream.pause()
        stream = MarkdownStream(links: .kit)
        id = nil
        generation = nil
        messageID = nil
        finishing = false
    }

    public func skipCompletion() {
        if finishing { reset() }
    }

    /// Session projections deliver snapshots, not deltas. Never append a
    /// replacement to stale text. A corrected snapshot starts a fresh stream.
    public func receive(_ draft: AssistantDraft?, generation: String?) {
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
            stream.revealPhrase()
            if !stream.document.preview.blocks.isEmpty || stream.document.preview.pending != nil { id = draft.id }
        }
    }

    private func appendSnapshot(_ source: String) {
        let previous = stream.document.source
        guard source.utf8.count > previous.utf8.count else { return }
        stream.append(String(source.dropFirst(previous.count)))
    }

    public func complete(_ message: TranscriptMessage?, generation: String?) {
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

}

public extension PacedAssistantDraft {
    /// Follow a conversation's provisional reply in a view: pace it while it
    /// arrives, then let the durable message catch it up.
    func follow(_ preview: AssistantDraft?, in messages: [TranscriptMessage]) {
        if let preview {
            receive(preview, generation: preview.id)
        } else if id != nil {
            if messages.last?.role == "assistant" {
                complete(messages.last, generation: id ?? "")
            } else if !messages.contains(where: { $0.id == id }) {
                reset()
            }
        }
    }
}
