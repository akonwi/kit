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
    @ObservationIgnored private var finishBeat = 0
    private(set) var id: String?
    private(set) var blocks: [MarkdownContent.Block] = []
    private(set) var fades = DraftFades()
    private let fadeEnabled: Bool
    var tuning = StreamingSettings() {
        didSet {
            if oldValue.phraseSize != tuning.phraseSize || oldValue.acceleration != tuning.acceleration {
                pace = Int(tuning.phraseSize); remainder = 0; finishBeat = 0
            }
            fades.configure(tuning)
        }
    }

    init(fadeEnabled: Bool = true, settings: StreamingSettings = .reading) {
        self.fadeEnabled = fadeEnabled
        tuning = settings
        pace = Int(settings.phraseSize)
        fades.configure(settings)
    }

    @ObservationIgnored private var tail = ""
    @ObservationIgnored private var startsParagraph = true
    @ObservationIgnored private var pace = 16
    @ObservationIgnored private var remainder = 0
    @ObservationIgnored private var target = ""
    @ObservationIgnored private var shown = ""
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var generation: String?
    @ObservationIgnored private var messageID: String?

    /// The real message is already in the session. Keep only an existing
    /// preview of that same trailing reply alive for a bounded catch-up.
    func complete(_ message: TranscriptMessage?, generation: String?) {
        guard let id, self.generation == generation, let message,
              message.id == id, message.role == "assistant" else { reset(); return }
        let final = Self.prosePrefix(message.text)
        guard final.hasPrefix(shown), final != shown else { reset(); return }
        target = final
        finishing = true
        startTicker(id)
    }

    func skipCompletion() {
        if finishing { reset() }
    }

    func receive(_ draft: AssistantDraft?, generation: String?, schedule: Bool = true) {
        guard let draft else { reset(); return }
        if Self.tracing { Self.log.notice("pacer received draft bytes=\(draft.text.utf8.count, privacy: .public)") }
        if self.generation != generation || (messageID != nil && messageID != draft.id) { reset() }
        self.generation = generation
        messageID = draft.id
        // Only provisional prose is paced; fenced blocks wait for final Markdown.
        let source = Self.prosePrefix(draft.text)
        // Once shown, the preview never rewrites text under the reader.
        guard source.hasPrefix(shown) else { return }
        target = source
        guard schedule, target != shown, ticker == nil else { return }
        // Short progress notes between tools may complete before the next
        // beat. Show the first readable phrase on delivery, not one beat later.
        if id == nil {
            guard reveal(id: draft.id), shown != target else { return }
        }
        startTicker(draft.id)
    }

    private func startTicker(_ key: String) {
        guard ticker == nil else { return }
        // One main-actor presentation task for this message, not one per delta.
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(self?.tuning.intervalMS ?? 75)) } catch { return }
                guard let self else { return }
                if !self.reveal(id: key) || self.shown == self.target {
                    if self.finishing { self.reset() } else { self.ticker = nil }
                    return
                }
            }
        }
    }

    func reset() {
        ticker?.cancel(); ticker = nil
        finishing = false; finishBeat = 0
        generation = nil
        id = nil
        fades = DraftFades()
        fades.configure(tuning)
        blocks = []; tail = ""; startsParagraph = true
        pace = Int(tuning.phraseSize); remainder = 0
        target = ""; shown = ""
        messageID = nil
    }

    @discardableResult func reveal(id: String, at date: Date = .now) -> Bool {
        guard id == messageID, target != shown else { return false }
        let cursor = target.index(target.startIndex, offsetBy: shown.count)
        let pending = target[cursor...]
        // About three beats per 48-character delivery. Ease into a backlog
        // rather than draining a whole delivery in a single frame.
        // Only the fast playground presets have a 36-beat cutoff.
        // The last beat also releases an unterminated word or omitted fence.
        if finishing {
            finishBeat += 1
            guard tuning.acceleration < 12 || finishBeat < 36 else { return false }
        }
        let budget = max(self.id == nil ? 8 : 0, pace + remainder + finishBeat * Int(tuning.acceleration))
        let amount = Self.revealCount(in: pending, preferred: budget)
        guard amount > 0 else {
            pace = Int(tuning.phraseSize); remainder = 0
            return false
        }
        let end = target.index(cursor, offsetBy: amount)
        if end == target.endIndex {
            pace = Int(tuning.phraseSize); remainder = 0
        } else {
            let base = Int(tuning.phraseSize)
            let step = Int((tuning.acceleration / 6).rounded())
            pace = pending.prefix(97).count > 96 ? min(base + 10 * step, pace + step) : max(base, pace - step)
            remainder = min(4, max(0, budget - amount))
        }
        let addition = target[cursor..<end]
        shown.append(contentsOf: addition)
        // A separator has no height until the next paragraph has content.
        for (index, line) in addition.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if index > 0 { startsParagraph = true; tail = "" }
            guard !line.isEmpty else { continue }
            tail.append(contentsOf: line)
            guard let block = Self.preview(tail) else { continue }
            if fadeEnabled {
                fades.append(block, at: startsParagraph ? blocks.count : blocks.count - 1,
                             replacing: startsParagraph ? nil : blocks.last, date: date)
            }
            if startsParagraph {
                blocks.append(block)
                startsParagraph = false
            } else {
                blocks[blocks.count - 1] = block
            }
        }
        if self.id == nil, !blocks.isEmpty {
            self.id = id
            if Self.tracing { Self.log.notice("pacer revealed first phrase") }
        }
        return true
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

    static func prosePrefix(_ source: String) -> String {
        // Keep inline source intact. Only the paced tail enters the parser;
        // a fence and its contents never enter the provisional renderer.
        let lines = source.prefix(8_000).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var visible = ""
        var blockBreak = false
        var fence: (marker: Character, count: Int, depth: Int)?
        for (index, line) in lines.enumerated() {
            let trimmed = line.drop(while: \.isWhitespace)
            let complete = index < lines.count - 1
            var body = trimmed, depth = 0
            while body.first == ">" {
                body = body.dropFirst().drop(while: \.isWhitespace)
                depth += 1
            }
            if let active = fence, depth >= active.depth {
                let markers = body.prefix { $0 == active.marker }
                if complete, depth == active.depth, markers.count >= active.count,
                   body.dropFirst(markers.count).allSatisfy(\.isWhitespace) { fence = nil }
                continue
            }
            fence = nil // Leaving a quote also ends its fence.
            if let marker = body.first, marker == "`" || marker == "~" {
                let count = body.prefix { $0 == marker }.count
                if count >= 3 { blockBreak = true; fence = (marker, count, depth); continue }
                if !complete && count == body.count { continue }
            }
            // Wait for the following line before committing a separator: a
            // trailing newline may still become a blank line or a fence.
            if trimmed.isEmpty { blockBreak = true; continue }
            let marker = trimmed.prefix { !$0.isWhitespace }
            let ordered = (marker.last == "." || marker.last == ")") && marker.count > 1
                && marker.dropLast().allSatisfy(\.isNumber)
            let block = trimmed.first == "#" || trimmed.first == ">" || ordered
                || marker == "-" || marker == "+" || marker == "*"
            guard !trimmed.allSatisfy({ $0 == "#" || $0.isWhitespace }) else { continue }
            if !visible.isEmpty {
                if blockBreak || block { visible.append("\n") }
                else if visible.last?.isWhitespace != true { visible.append(" ") }
            }
            visible.append(contentsOf: trimmed)
            blockBreak = block || line.hasSuffix("  ") || line.hasSuffix("\\")
        }
        return visible
    }

    /// A single display paragraph, never cached as a final document. Keep
    /// unsupported structures literal and links inert until completion.
    static func preview(_ source: String) -> MarkdownContent.Block? {
        guard !source.allSatisfy({ $0 == "#" || $0.isWhitespace }) else { return nil }
        guard source.contains(where: { "#*_`".contains($0) }) else { return .paragraph(AttributedString(source)) }
        let block = MarkdownContent(source: displayCopy(source), links: .web).blocks.first
        switch block {
        case .heading(let level, var value):
            value.link = nil
            return .heading(level, value)
        case .paragraph(var value):
            value.link = nil
            return .paragraph(value)
        default: return .paragraph(AttributedString(source))
        }
    }

    // Close a simple open span on the display copy only. A closing marker,
    // escaped marker or intraword underscore isn't a new opener. Leave
    // ambiguous/nested syntax to Swift Markdown rather than guessing a tree.
    private static func displayCopy(_ source: String) -> String {
        let text = source.trimmingCharacters(in: .whitespaces)
        guard let last = text.lastIndex(where: { "*_`".contains($0) }) else { return text }
        let after = text.index(after: last)
        guard after < text.endIndex, !text[after].isWhitespace else { return text }
        var start = last
        while start > text.startIndex, text[text.index(before: start)] == text[last] {
            start = text.index(before: start)
        }
        guard start == text.startIndex || text[text.index(before: start)].isWhitespace,
              text.distance(from: start, to: after) <= 2 else { return text }
        return text + text[start...last]
    }
}
