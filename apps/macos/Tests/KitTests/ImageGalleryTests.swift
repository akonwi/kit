import AppKit
import KitTranscript
import SwiftUI
import Testing
@testable import Kit

/// Fixed images for galleries: each a solid colour, at a known size.
@MainActor final class FixtureGalleryImages: GalleryImageLoading {
    var sizes: [String: CGSize]
    var colors: [String: NSColor]
    var failing: Set<String> = []
    private(set) var thumbnailRequests: [String: Int] = [:]

    init(_ images: [(id: String, size: CGSize, color: NSColor)]) {
        sizes = Dictionary(uniqueKeysWithValues: images.map { ($0.id, $0.size) })
        colors = Dictionary(uniqueKeysWithValues: images.map { ($0.id, $0.color) })
    }

    func pixelSizes(_ images: [GalleryImage]) async -> [String: CGSize] { sizes.filter { id, _ in images.contains { $0.id == id } } }
    func cachedPixelSize(_ image: GalleryImage) -> CGSize? { sizes[image.id] }
    func cachedByteCount(_ image: GalleryImage) -> Int64? { 412_000 }
    func cachedThumbnail(_ image: GalleryImage, maxPixel: Int) -> CGImage? { nil }
    func thumbnail(_ image: GalleryImage, maxPixel: Int) async throws -> CGImage {
        thumbnailRequests[image.id, default: 0] = max(thumbnailRequests[image.id] ?? 0, maxPixel)
        if failing.contains(image.id) { throw TranscriptAttachmentStore.Failure.notLoaded(image: true) }
        return Self.solid(colors[image.id] ?? .gray, size: CGSize(width: 8, height: 8))
    }
    func data(_ image: GalleryImage) async throws -> Data { Data() }

    static func solid(_ color: NSColor, size: CGSize) -> CGImage {
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(color.usingColorSpace(.sRGB)!.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        return context.makeImage()!
    }
}

/// Several images in a message or a run of tool calls show as one gallery:
/// a filmstrip of tiles as wide as their shapes, or one image with its
/// caption; and the image tab steps through them.
@MainActor struct ImageGalleryTests {
    static let screenshot = CGSize(width: 1440, height: 900)
    static let phone = CGSize(width: 1170, height: 2532)

    @Test func tilesTakeTheirImagesShapeWithinBounds() {
        #expect(FilmstripLayout.tileWidth(for: Self.screenshot) == 240)
        #expect(FilmstripLayout.tileWidth(for: Self.phone) == 69)
        // A panorama crops to 400 pt; a sliver keeps 48 pt.
        #expect(FilmstripLayout.tileWidth(for: CGSize(width: 6000, height: 800)) == 400)
        #expect(FilmstripLayout.tileWidth(for: CGSize(width: 40, height: 2000)) == 48)
        // Before the server says a size, a tile is 16:10.
        #expect(FilmstripLayout.tileWidth(for: nil) == 240)
        #expect(FilmstripLayout.tileWidth(for: .zero) == 240)
    }

    @Test func aLoneImageFitsWithin240PointsAndItsPixels() {
        #expect(FilmstripLayout.singleSize(for: Self.screenshot, width: 716) == CGSize(width: 384, height: 240))
        // Small images aren't enlarged.
        #expect(FilmstripLayout.singleSize(for: CGSize(width: 200, height: 100), width: 716) == CGSize(width: 200, height: 100))
        // A panorama is held to the column.
        #expect(FilmstripLayout.singleSize(for: CGSize(width: 3000, height: 500), width: 716) == CGSize(width: 716, height: 119))
        #expect(FilmstripLayout.singleSize(for: nil, width: 716) == CGSize(width: 384, height: 240))
        #expect(FilmstripLayout.decodePixels(points: 240, scale: 2) == 480)
    }

    @Test func aMessagesLoadableImagesFormItsGalleryAndOtherFilesKeepCards() {
        let attachments = [
            TranscriptAttachment(id: "a", filename: "empty.png", mediaType: "image/png", isImage: true),
            TranscriptAttachment(id: "log", filename: "crash.log", mediaType: "text/plain", isImage: false),
            TranscriptAttachment(id: nil, filename: "missing.png", mediaType: nil, isImage: true),
            TranscriptAttachment(id: "b", filename: "error.jpg", mediaType: "image/jpeg", isImage: false),
        ]
        let parts = TranscriptGalleries.split(attachments)
        #expect(parts.images == [GalleryImage(id: "a", filename: "empty.png", mediaType: "image/png"),
                                 GalleryImage(id: "b", filename: "error.jpg", mediaType: "image/jpeg")])
        #expect(parts.others.map(\.filename) == ["crash.log", "missing.png"])
    }

    @Test func aRunsShownImagesFormOneGalleryWithTheirCaptions() {
        func show(_ id: String, _ caption: String?) -> ToolActivity {
            let arguments = caption.map { #"{"path":"/tmp/\#(id).png","caption":"\#($0)"}"# } ?? #"{"path":"/tmp/\#(id).png"}"#
            return ToolActivity(id: id, name: "show_image", summary: "", output: "", arguments: arguments, failed: false,
                                attachments: [TranscriptAttachment(id: id, filename: id + ".png", mediaType: "image/png", isImage: true)])
        }
        let screenshot = ToolActivity(id: "shot", name: "browser__screenshot", summary: "", output: "", failed: false,
                                      attachments: [TranscriptAttachment(id: "shot", filename: "shot.png", mediaType: "image/png", isImage: true)])
        let images = TranscriptGalleries.shownImages([show("empty", "Empty state"), screenshot, show("loading", "  "), show("error", nil)])
        #expect(images == [
            GalleryImage(id: "empty", filename: "empty.png", mediaType: "image/png", caption: "Empty state"),
            GalleryImage(id: "loading", filename: "loading.png", mediaType: "image/png"),
            GalleryImage(id: "error", filename: "error.png", mediaType: "image/png"),
        ])
        #expect(TranscriptGalleries.caption("not json") == nil)
    }

    @Test func aGalleryStepsWithinItsEnds() {
        let gallery = ImageGallery(images: ["a", "b", "c"].map { GalleryImage(id: $0, filename: $0 + ".png") }, index: 1)
        #expect(gallery.current.id == "b" && gallery.hasPrevious && gallery.hasNext)
        gallery.step(1)
        #expect(gallery.current.id == "c" && !gallery.hasNext)
        gallery.step(1)
        #expect(gallery.current.id == "c")
        gallery.step(-5)
        #expect(gallery.current.id == "a" && !gallery.hasPrevious)
        #expect(ImageGallery(images: [GalleryImage(id: "a", filename: "a.png")], index: 4).index == 0)
    }

    /// A gallery has one tab, named by its first image and titled by the one
    /// it shows; opening another of its images shows that one there.
    @Test func aGalleryOpensInOneTabBesideTheTranscript() {
        let workspace = WorkspaceState()
        let images = ["a", "b", "c"].map { GalleryImage(id: $0, filename: $0 + ".png") }
        workspace.openImages(ImageGallery(images: images, index: 1), beside: .conversation)
        let pane = WorkspacePane.image(id: "a", filename: "a.png")
        #expect(workspace.selected == pane)
        #expect(workspace.title(of: pane) == "b.png")
        workspace.select(.conversation)
        workspace.openImages(ImageGallery(images: images, index: 2), beside: .conversation)
        #expect(workspace.selected == pane)
        #expect(workspace.panes.filter { if case .image = $0 { true } else { false } }.count == 1)
        #expect(workspace.imageGallery(pane)?.current.id == "c")
        #expect(workspace.title(of: pane) == "c.png")
        // Another gallery starting with the same image takes the tab over.
        workspace.openImages(ImageGallery(images: Array(images.prefix(2)), index: 0), beside: .conversation)
        #expect(workspace.imageGallery(pane)?.images.count == 2)
        workspace.close(pane)
        #expect(workspace.imageGallery(pane) == nil)
        #expect(workspace.title(of: pane) == "a.png")
    }

    @Test func theTabKeepsOnlyTheShownImageAndItsNeighboursDecoded() throws {
        let order = ["a", "b", "c", "d"].map { GalleryImage(id: $0, filename: $0) }
        let pixel = try #require(LoadedImage(data: Self.png))
        let all = Dictionary(uniqueKeysWithValues: order.map { ($0.id, pixel) })
        #expect(Set(ImagePane.keeping(all, near: "c", in: order).keys) == ["b", "c", "d"])
        #expect(Set(ImagePane.keeping(all, near: "a", in: order).keys) == ["a", "b"])
        #expect(Set(ImagePane.keeping(all, near: "z", in: order).keys) == [])
    }

    static var png: Data {
        let image = FixtureGalleryImages.solid(.red, size: CGSize(width: 2, height: 2))
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])!
    }

    // MARK: Presentation

    private func host<V: View>(_ view: V, loader: FixtureGalleryImages, width: CGFloat, height: CGFloat,
                               theme: MicaTheme) -> (NSHostingView<AnyView>, NSWindow) {
        let host = NSHostingView(rootView: AnyView(view
            .frame(width: width, height: height, alignment: .topLeading)
            .environment(\.mica, theme)
            .environment(\.transcriptImages, loader)
            .environment(\.transcriptImageActions, TranscriptImageActions(open: { _, _ in }, fail: { _ in }))
            .background(theme.surface)))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: width, height: height))
        window.contentView = host
        window.orderFront(nil)
        return (host, window)
    }

    /// Three images in a 716 pt column: a screenshot, a phone screenshot and
    /// another screenshot, 240, 69 and 240 pt wide with 6 pt between, all
    /// 150 pt tall.
    @Test func aFilmstripLaysTilesOutByShape() async throws {
        let theme = MicaTheme(dark: true)
        let loader = FixtureGalleryImages([("a", Self.screenshot, .systemRed), ("b", Self.phone, .systemGreen),
                                           ("c", Self.screenshot, .systemBlue)])
        let images = ["a", "b", "c"].map { GalleryImage(id: $0, filename: $0 + ".png") }
        let (view, window) = host(TranscriptFilmstrip(images: images), loader: loader, width: 716, height: 170, theme: theme)
        defer { window.close() }
        try await eventually { AskRowLayoutTests.runs(view, y: 75, background: theme.surface).count == 3 }
        let runs = AskRowLayoutTests.runs(view, y: 75, background: theme.surface)
        #expect(runs.count == 3, "runs \(runs)")
        let expected: [ClosedRange<CGFloat>] = [0...240, 246...315, 321...561]
        for (run, want) in zip(runs, expected) {
            #expect(abs(run.lowerBound - want.lowerBound) <= 1 && abs(run.upperBound - want.upperBound) <= 1, "runs \(runs)")
        }
        // Nothing is painted below the strip's 150 pt.
        #expect(AskRowLayoutTests.runs(view, y: 155, background: theme.surface).isEmpty)
        // Tiles decode at their size on a 2× screen, not 1200 px.
        #expect(loader.thumbnailRequests["a"].map { $0 <= 480 } == true, "\(loader.thumbnailRequests)")
    }

    /// Four screenshots overflow 716 pt: the strip shows a › over its right
    /// edge, and the last visible tile fades into the surface beneath it.
    @Test func anOverflowingFilmstripOffersMoreOverItsEdge() async throws {
        let theme = MicaTheme(dark: false)
        let loader = FixtureGalleryImages(["a", "b", "c", "d"].map { ($0, Self.screenshot, NSColor.black) })
        let images = ["a", "b", "c", "d"].map { GalleryImage(id: $0, filename: $0 + ".png") }
        let (view, window) = host(TranscriptFilmstrip(images: images), loader: loader, width: 716, height: 170, theme: theme)
        defer { window.close() }
        try await eventually { !AskRowLayoutTests.runs(view, y: 75, background: theme.surface).isEmpty }
        try await Task.sleep(for: .milliseconds(150))
        let bitmap = try #require(Self.bitmap(view))
        // The › button: a raised circle, 28 pt across, 6 pt from the right
        // edge, centred on the strip.
        let button = try #require(Self.color(bitmap, x: 716 - 6 - 14, y: 75, view: view))
        let raised = try #require(NSColor(theme.raised).usingColorSpace(.sRGB))
        #expect(Self.close(button, raised), "button centre \(button)")
        // Left of the button the fade lets the surface through; further in,
        // the black tile is solid.
        let faded = try #require(Self.color(bitmap, x: 716 - 2, y: 30, view: view))
        let solid = try #require(Self.color(bitmap, x: 600, y: 30, view: view))
        #expect(faded.brightnessComponent > 0.8, "faded \(faded)")
        #expect(solid.brightnessComponent < 0.1, "solid \(solid)")
        // At the start there's nothing before: the first tile isn't faded.
        let first = try #require(Self.color(bitmap, x: 2, y: 30, view: view))
        #expect(first.brightnessComponent < 0.1, "first \(first)")
    }

    /// One screenshot shows 384 × 240 pt, with its name and size under it.
    @Test func aLoneImageShowsLargerWithItsCaption() async throws {
        let theme = MicaTheme(dark: true)
        let loader = FixtureGalleryImages([("a", Self.screenshot, .systemRed)])
        let (view, window) = host(TranscriptSingleImage(image: GalleryImage(id: "a", filename: "empty.png")),
                                  loader: loader, width: 716, height: 280, theme: theme)
        defer { window.close() }
        try await eventually { AskRowLayoutTests.runs(view, y: 120, background: theme.surface).count == 1 }
        let image = try #require(AskRowLayoutTests.runs(view, y: 120, background: theme.surface).first)
        #expect(abs(image.lowerBound) <= 1 && abs(image.upperBound - 384) <= 1, "image \(image)")
        #expect(AskRowLayoutTests.runs(view, y: 238, background: theme.surface).first.map { $0.upperBound >= 383 } == true)
        // The caption's line sits 6 pt below the image.
        let caption = AskRowLayoutTests.runs(view, y: 252, background: theme.surface)
        #expect(!caption.isEmpty && caption.last!.upperBound < 200, "caption \(caption)")
    }

    /// A tile that fails says so with Retry, at the size it would have had.
    @Test func aFailedTileKeepsItsSizeAndOffersRetry() async throws {
        let theme = MicaTheme(dark: false)
        let loader = FixtureGalleryImages([("a", Self.screenshot, .systemRed), ("b", Self.screenshot, .systemBlue)])
        loader.failing = ["a"]
        let images = ["a", "b"].map { GalleryImage(id: $0, filename: $0 + ".png") }
        let (view, window) = host(TranscriptFilmstrip(images: images), loader: loader, width: 716, height: 170, theme: theme)
        defer { window.close() }
        try await eventually { Self.color(Self.bitmap(view)!, x: 120, y: 5, view: view).map { Self.close($0, NSColor(theme.raised)) } == true }
        // The failed tile is the raised fill across its 240 pt; the next tile starts after the gap.
        let raised = try #require(NSColor(theme.raised).usingColorSpace(.sRGB))
        let bitmap = try #require(Self.bitmap(view))
        #expect(Self.close(try #require(Self.color(bitmap, x: 238, y: 5, view: view)), raised))
        let next = try #require(Self.color(bitmap, x: 250, y: 5, view: view))
        #expect(!Self.close(next, raised), "next \(next)")
    }

    static func bitmap(_ view: NSView) -> NSBitmapImageRep? {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    static func color(_ bitmap: NSBitmapImageRep, x: CGFloat, y: CGFloat, view: NSView) -> NSColor? {
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        return bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)
    }

    static func close(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let a = a.usingColorSpace(.sRGB), let b = b.usingColorSpace(.sRGB) else { return false }
        return abs(a.redComponent - b.redComponent) < 0.03 && abs(a.greenComponent - b.greenComponent) < 0.03
            && abs(a.blueComponent - b.blueComponent) < 0.03
    }
}
