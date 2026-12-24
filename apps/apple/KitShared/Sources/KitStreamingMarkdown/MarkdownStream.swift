import KitTranscript
import SwiftUI

/// One message. Delivery can stop before the last visible phrase. No view or
/// transport owns the reveal clock, so recycling a row does not restart it.
@MainActor @Observable public final class MarkdownStream {
    public struct Configuration: Sendable {
        let interval: Duration
        let phraseSize: Int
        let acceleration: Int
        let fade: Double
        let opacity: Double

        public init(interval: Duration = .milliseconds(120), phraseSize: Int = 7,
                    fadeDuration: Duration = .milliseconds(300), initialOpacity: Double = 0.2,
                    acceleration: Int = 1) {
            self.interval = max(.milliseconds(1), interval)
            self.phraseSize = max(1, phraseSize)
            self.acceleration = max(0, acceleration)
            fade = min(60, max(0, fadeDuration / .seconds(1)))
            opacity = min(1, max(0, initialOpacity))
        }
    }

    public var configuration: Configuration { didSet { configureFade() } }
    /// Show incoming text without a reveal clock or fade backlog.
    public var revealsImmediately = false {
        didSet {
            guard revealsImmediately, !oldValue else { return }
            clock?.cancel()
            clock = nil
            resetFades()
            flush()
        }
    }
    public private(set) var document: StreamingDocument
    public private(set) var paused = false
    public var finished: Bool { document.finished }
    package var onFinish: (() -> Void)?
    public var onParse: ((Duration) -> Void)?
    private let links: MarkdownLinks
    fileprivate var fades = DraftFades()
    @_spi(Testing) public var testFades: DraftFades { fades }
    @ObservationIgnored private var clock: Task<Void, Never>?

    /// `links` is the host's Markdown link policy; Kit passes `.kit`. The
    /// default keeps the library usable without Kit's link rules.
    public init(links: MarkdownLinks = .web, configuration: Configuration = .init()) {
        self.links = links
        self.configuration = configuration
        document = StreamingDocument(links: links)
        configureFade()
    }

    private func configureFade() {
        fades.configure(duration: configuration.fade, initialOpacity: configuration.opacity)
    }

    public func append(_ delta: String) {
        guard !document.ended, !delta.isEmpty else { return }
        document.append(delta)
        if revealsImmediately { flush() } else { schedule() }
    }

    public func finish() {
        guard !document.ended else { return }
        let previous = document.blocks
        document.append("", final: true)
        if document.finished, previous != document.blocks { resetFades() }
        if finished { onFinish?() } else { schedule() }
    }

    public func pause() {
        paused = true
        clock?.cancel()
        clock = nil
    }

    public func resume() {
        paused = false
        schedule()
    }

    /// Reveal everything received so far, including partial words.
    public func flush() { reveal(step: true) }

    /// Discard unseen text and finalize just what the reader has seen.
    public func interrupt() {
        guard !finished else { return }
        pause()
        let prefix = String(document.source.prefix(document.visibleCount))
        document = StreamingDocument(links: links)
        document.append(prefix, final: true)
        flush()
    }

    private func schedule() {
        guard !revealsImmediately, !paused, clock == nil, document.hasPending else { return }
        clock = Task { [weak self] in
            while let interval = self?.configuration.interval {
                do { try await Task.sleep(for: interval) } catch { return }
                guard !Task.isCancelled, let self else { return }
                let before = document.visibleCount
                reveal(step: false)
                // A short unfinished word needs new input, not another tick.
                if !document.hasPending || before == document.visibleCount {
                    clock = nil
                    return
                }
            }
        }
    }

    private func resetFades() {
        fades = DraftFades()
        configureFade()
    }

    package func revealPhrase() { reveal(step: false) }

    @_spi(Testing) public func reveal(step: Bool, date: Date = .now) {
        guard document.hasPending else { return }
        defer { if finished { onFinish?() } }
        let previous = document.preview.blocks
        let started = ContinuousClock.now
        document.reveal(phraseSize: configuration.phraseSize, acceleration: configuration.acceleration, step: step)
        let displayed = document.preview.blocks
        defer { if previous != displayed { onParse?(started.duration(to: .now)) } }
        if step || previous.count > displayed.count {
            resetFades()
            return
        }
        for (index, block) in displayed.enumerated() {
            let old = index < previous.count ? previous[index] : nil
            if old != block { fades.append(block, at: index, replacing: old, date: date) }
        }
    }
}

/// The host supplies its normal block renderer. Only that renderer is ticked
/// during prose fades; keep rich placeholders outside the animated content.
public struct StreamingMarkdownView<Content: View>: View {
    private let stream: MarkdownStream
    private let color: Color
    private let content: ([MarkdownContent.Block]) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(stream: MarkdownStream, color: Color = .primary,
                @ViewBuilder content: @escaping ([MarkdownContent.Block]) -> Content) {
        self.stream = stream
        self.color = color
        self.content = content
    }

    public var body: some View {
        let blocks = stream.document.preview.blocks
        let fades = stream.fades
        if !reduceMotion, let start = fades.latest {
            TimelineView(.explicit((0...fades.frames).map { start.addingTimeInterval(Double($0) / 60) })) { tick in
                content(fades.paint(blocks, at: tick.date, color: color))
            }
        } else {
            content(blocks)
        }
    }
}
