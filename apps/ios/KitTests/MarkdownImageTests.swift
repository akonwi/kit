import Foundation
import KitPresentation
import KitTranscript
import Testing

@MainActor
struct MarkdownImageTests {
    @Test func imageLookupDoesNotParseProseWithoutAnImage() {
        let text = "A paragraph with **emphasis** and [a link](https://example.com)."
        func parse() -> MarkdownContent {
            Issue.record("Image lookup should not parse image-free prose")
            return MarkdownContent(source: text, links: .kit)
        }
        #expect(MarkdownImageResolver.references(text, content: parse()).isEmpty)
    }

    @Test func onlyStandaloneImagesResolve() {
        let source = "Before\n\n![A diagram](https://example.com/a.png)\n\nText with ![inline](https://example.com/b.png) after.\n\n```\n![code](https://example.com/c.png)\n```"
        let content = MarkdownContent(source: source, links: .web)
        let images = MarkdownImageResolver.references(source, content: content)
        #expect(images.count == 1)
        let image = images[1]
        #expect(image?.path == "https://example.com/a.png")
        #expect(image?.alt == "A diagram")
    }

    @Test func oneRequestPerReferenceAndFailuresStayFailed() async throws {
        let calls = Calls()
        let resolver = MarkdownImageResolver { path in
            await calls.record(path)
            return path.hasSuffix("bad.png") ? nil : MarkdownImageLoader.decode(Self.png)
        }
        let good = MarkdownImageResolver.Reference(line: 1, path: "https://example.com/a.png", alt: "A")
        let bad = MarkdownImageResolver.Reference(line: 3, path: "https://example.com/bad.png", alt: "B")
        resolver.request(good)
        resolver.request(good)
        resolver.request(bad)
        try await eventually { await calls.count == 2 && resolver.phases.count == 2 }
        guard case .failed = resolver.phases[bad] else { Issue.record("Expected a failed image"); return }
        resolver.request(bad)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await calls.count == 2)
    }

    @Test func onlyWebAddressesLoad() async {
        #expect(await MarkdownImageLoader.remote("/etc/passwd") == nil)
        #expect(await MarkdownImageLoader.remote("file:///etc/passwd") == nil)
        #expect(await MarkdownImageLoader.remote("kit-icon.png") == nil)
    }

    @Test func sharedCacheAnswersOneDownloadForConcurrentRequests() async throws {
        let calls = Calls()
        let cache = MarkdownImageCache()
        let url = URL(string: "https://example.com/\(UUID()).png")!
        async let first = cache.image(for: url) {
            await calls.record(url.absoluteString)
            try await Task.sleep(for: .milliseconds(50))
            return Self.png
        }
        async let second = cache.image(for: url) {
            await calls.record(url.absoluteString)
            return Self.png
        }
        let (a, b) = await (first, second)
        #expect(a != nil && b != nil)
        #expect(await calls.count == 1)
        _ = await cache.image(for: url) { Data() }
        #expect(await calls.count == 1)
    }

    @Test func cacheEvictsToItsByteLimit() async {
        let cache = MarkdownImageCache()
        await cache.setByteLimit(1)
        let url = URL(string: "https://example.com/\(UUID()).png")!
        _ = await cache.image(for: url) { Self.png }
        let again = await cache.image(for: url) { Data() }
        #expect(again == nil)
    }

    /// A 1×1 PNG.
    nonisolated static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
}

private func eventually(_ condition: @MainActor () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw Timeout()
}

private struct Timeout: Error {}

private actor Calls {
    private(set) var count = 0
    func record(_ value: String) { count += 1 }
}
