import KitTranscript
import SwiftUI

/// One owner per message, outside the lifetime of either hosted row.
@MainActor @Observable final class MarkdownImageResolver {
    struct Reference: Hashable {
        let line: Int
        let path: String
        let alt: String
    }
    enum Phase {
        case loading, loaded(NSImage, Date), failed
    }
    private(set) var phases: [Reference: Phase] = [:]
    private let load: @MainActor (String) async -> NSImage?

    init(load: @escaping @MainActor (String) async -> NSImage?) { self.load = load }

    func request(_ reference: Reference) {
        guard phases[reference] == nil else { return }
        phases[reference] = .loading
        Task { [weak self, load] in
            let image = await load(reference.path)
            self?.phases[reference] = image.map { .loaded($0, .now) } ?? .failed
        }
    }

    /// Only standalone image paragraphs. Inline images retain Kit's text fallback.
    static func references(_ source: String, content: MarkdownContent) -> [Int: Reference] {
        guard source.contains("![") else { return [:] }
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var result: [Int: Reference] = [:]
        for (index, range) in content.lines.enumerated() {
            guard case .paragraph = content.blocks[index], let range, range.count == 1,
                  lines.indices.contains(range.lowerBound - 1),
                  let match = lines[range.lowerBound - 1].wholeMatch(of: /!\[([^\]]*)\]\(([^()\s]+)\)\s*/) else { continue }
            result[index] = Reference(line: range.lowerBound, path: String(match.2), alt: String(match.1))
        }
        return result
    }
}

extension EnvironmentValues {
    @Entry var markdownImages: MarkdownImageResolver? = nil
}

struct MarkdownImageView: View {
    let resolver: MarkdownImageResolver
    let reference: MarkdownImageResolver.Reference
    let fallback: AttributedString
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.streamingRichFade) private var duration

    var body: some View {
        Group {
            switch resolver.phases[reference] {
            case .none, .loading:
                ProgressView().frame(width: 128, height: 128).accessibilityLabel(reference.alt)
            case .failed:
                MarkdownInline(value: fallback).lineSpacing(5)
            case .loaded(let image, let start):
                let picture = Image(nsImage: image).resizable().scaledToFit().frame(width: 128, height: 128)
                    .accessibilityLabel(reference.alt)
                if !reduceMotion, duration > 0, Date.now.timeIntervalSince(start) < duration {
                    TimelineView(.explicit((0...60).map { start.addingTimeInterval(Double($0) * duration / 60) })) { tick in
                        picture.opacity(min(1, max(0, tick.date.timeIntervalSince(start) / duration)))
                    }
                } else { picture }
            }
        }.task(id: reference) { resolver.request(reference) }
    }
}
