import CoreGraphics
import Foundation
import ImageIO
import KitConversationUI
import KitStreamingMarkdown
import KitTranscript
import SwiftUI

/// One owner per message for the images its Markdown shows, kept outside the
/// lifetime of a streaming or completed row so a loaded image survives handoff.
@MainActor @Observable public final class MarkdownImageResolver {
    public struct Reference: Hashable, Sendable {
        /// The image's first source line, so the same image keeps its identity.
        public let line: Int
        public let path: String
        public let alt: String

        public init(line: Int, path: String, alt: String) {
            self.line = line
            self.path = path
            self.alt = alt
        }
    }

    public enum Phase {
        case loading
        case loaded(CGImage, Date)
        case failed
    }

    public private(set) var phases: [Reference: Phase] = [:]
    private let load: @Sendable (String) async -> CGImage?

    public init(load: @escaping @Sendable (String) async -> CGImage?) { self.load = load }

    /// The production resolver. Only web addresses are fetched, through an
    /// ephemeral session with no cookies, and the decoded images are shared.
    public static let shared = MarkdownImageResolver(load: MarkdownImageLoader.remote)

    public func request(_ reference: Reference) {
        guard phases[reference] == nil else { return }
        phases[reference] = .loading
        Task { [weak self, load] in
            let image = await load(reference.path)
            guard !Task.isCancelled else { return }
            self?.phases[reference] = image.map { .loaded($0, .now) } ?? .failed
        }
    }

    /// Only standalone image paragraphs resolve. An image inside a sentence
    /// keeps Kit's text fallback, so prose is never replaced by a picture.
    public static func references(_ source: String, content: @autoclosure () -> MarkdownContent) -> [Int: Reference] {
        guard source.contains("![") else { return [:] }
        let content = content()
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var result: [Int: Reference] = [:]
        for (index, range) in content.lines.enumerated() {
            guard content.blocks.indices.contains(index), case .paragraph = content.blocks[index],
                  let range, range.count == 1, lines.indices.contains(range.lowerBound - 1),
                  let match = lines[range.lowerBound - 1].wholeMatch(of: /!\[([^\]]*)\]\(([^()\s]+)\)\s*/) else { continue }
            result[index] = Reference(line: range.lowerBound, path: String(match.2), alt: String(match.1))
        }
        return result
    }
}

/// Resolve image positions on a text update, outside the fade timeline.
/// Fading only recolors the blocks and cannot change the image references.
public struct StreamingMarkdownWithImages<Content: View>: View {
    private let stream: MarkdownStream
    private let color: Color
    private let content: ([MarkdownContent.Block], [Int: MarkdownImageResolver.Reference]) -> Content

    public init(stream: MarkdownStream, color: Color,
                @ViewBuilder content: @escaping ([MarkdownContent.Block], [Int: MarkdownImageResolver.Reference]) -> Content) {
        self.stream = stream
        self.color = color
        self.content = content
    }

    public var body: some View {
        let source = String(stream.document.source.prefix(stream.document.visibleCount))
        let images = MarkdownImageResolver.references(source, content: MarkdownContent(source: source, links: .kit))
        StreamingMarkdownView(stream: stream, color: color) { blocks in
            content(blocks, images)
        }
    }
}

/// Downloads for Markdown images. A bare destination is never read from disk:
/// only http and https addresses load, so a reply can't show arbitrary files.
public enum MarkdownImageLoader {
    /// The largest image accepted, before decoding.
    public static let byteLimit = 8 << 20

    public static func remote(_ path: String) async -> CGImage? {
        guard let url = URL(string: path), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host() != nil else { return nil }
        return await MarkdownImageCache.shared.image(for: url) {
            try await download(url)
        }
    }

    static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= byteLimit, (http.mimeType ?? "").hasPrefix("image/") else {
            throw URLError(.cannotDecodeContentData)
        }
        return data
    }

    /// No cookies, credentials, or shared cache: one request per image, not a
    /// durable profile of what a session has shown.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration)
    }()

    public static func decode(_ data: Data) -> CGImage? {
        guard data.count <= byteLimit, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// Decoded images shared by every row that shows the same address, with
/// concurrent requests for one address answered by a single download.
public actor MarkdownImageCache {
    public static let shared = MarkdownImageCache()
    /// Roughly how many decoded pixels to keep; large images evict first.
    public var byteLimit = 64 << 20
    private var images: [URL: CGImage] = [:]
    private var costs: [URL: Int] = [:]
    private var order: [URL] = []
    private var total = 0
    private var requesting: [URL: Task<CGImage?, Never>] = [:]
    private var failed: [URL] = []

    public init() {}

    public func image(for url: URL, load: @escaping @Sendable () async throws -> Data) async -> CGImage? {
        if let image = images[url] {
            order.removeAll { $0 == url }
            order.append(url)
            return image
        }
        guard !failed.contains(url) else { return nil }
        if let request = requesting[url] { return await request.value }
        let request = Task { () -> CGImage? in
            guard let data = try? await load() else { return nil }
            return MarkdownImageLoader.decode(data)
        }
        requesting[url] = request
        let image = await request.value
        requesting[url] = nil
        guard let image else {
            failed.append(url)
            if failed.count > 100 { failed.removeFirst() }
            return nil
        }
        insert(url, image)
        return image
    }

    private func insert(_ url: URL, _ image: CGImage) {
        let cost = image.height * image.bytesPerRow
        images[url] = image
        costs[url] = cost
        order.append(url)
        total += cost
        while total > byteLimit, let oldest = order.first {
            order.removeFirst()
            total -= costs.removeValue(forKey: oldest) ?? 0
            images[oldest] = nil
        }
    }

    public func setByteLimit(_ limit: Int) { byteLimit = max(0, limit) }

    public func removeAll() {
        images.removeAll()
        costs.removeAll()
        order.removeAll()
        failed.removeAll()
        total = 0
    }
}

extension EnvironmentValues {
    /// The images a Markdown view may load. Kit's apps leave it unset except
    /// where a message owns its state, such as the streaming playground.
    @Entry public var markdownImages: MarkdownImageResolver? = nil
}

/// A standalone Markdown image: while it loads, the picture once it arrives,
/// or the Markdown text when it can't be loaded.
public struct MarkdownImageView<Fallback: View>: View {
    private let resolver: MarkdownImageResolver
    private let reference: MarkdownImageResolver.Reference
    private let maxWidth: CGFloat?
    private let maxHeight: CGFloat
    private let fallback: () -> Fallback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    public init(resolver: MarkdownImageResolver, reference: MarkdownImageResolver.Reference,
                maxWidth: CGFloat? = nil, maxHeight: CGFloat = 420,
                @ViewBuilder fallback: @escaping () -> Fallback) {
        self.resolver = resolver
        self.reference = reference
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.fallback = fallback
    }

    public var body: some View {
        switch resolver.phases[reference] {
        case .none, .loading:
            RoundedRectangle(cornerRadius: 8)
                .fill(.quaternary)
                .frame(width: maxWidth == nil ? 160 : min(160, maxWidth!), height: 96)
                .overlay { KitSpinner().accessibilityHidden(true) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(reference.alt.isEmpty ? "Image loading" : "Loading image: \(reference.alt)")
        case .failed:
            fallback()
        case .loaded(let image, _):
            Image(image, scale: 1, label: Text(reference.alt))
                .resizable()
                .scaledToFit()
                .frame(maxWidth: maxWidth, maxHeight: maxHeight, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .opacity(appeared || reduceMotion ? 1 : 0)
                .onAppear { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { appeared = true } }
                .accessibilityHidden(reference.alt.isEmpty)
        }
    }
}

extension MarkdownImageView {
    /// Requests the image and keeps the request with the resolver, not the
    /// row, so a recycled row doesn't download it again.
    public func loadsOnAppear() -> some View {
        task(id: reference) { resolver.request(reference) }
    }
}
