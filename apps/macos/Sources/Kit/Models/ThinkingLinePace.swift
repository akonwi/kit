import KitPresentation
/// Presentation state for one ephemeral thought line. A new line supersedes
/// unfinished text, but the visible line stays put until there is a replacement.
@MainActor struct ThinkingLinePace {
    private(set) var visible: String?
    private var target = ""
    private var shown = ""
    private var waitingBeats = 0

    var pending: Bool { target != shown }

    mutating func receive(_ line: String) {
        guard line != target else { return }
        // Do not cut Markdown source mid-link or code span. Large lines take
        // the existing immediate path rather than creating a long reveal queue.
        if line.prefix(513).count > 512 {
            target = line
            shown = line
            visible = line
            waitingBeats = 0
            return
        }
        if !line.hasPrefix(shown) { shown = "" }
        target = line
    }

    mutating func reveal() {
        guard pending else { return }
        let cursor = target.index(target.startIndex, offsetBy: shown.count)
        let remaining = target[cursor...]
        let count = PacedAssistantDraft.revealCount(in: remaining)
        if count == 0 {
            // The feed trims trailing spaces. Bound the wait since the last
            // reveal even if new short, unpunctuated lines keep arriving.
            waitingBeats += 1
            guard waitingBeats == 4 else { return }
            shown = target
        } else {
            shown.append(contentsOf: remaining.prefix(count))
            waitingBeats = 0
        }
        if shown.contains(where: { !$0.isWhitespace }) { visible = shown }
    }
}
