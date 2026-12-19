import AVFoundation
import KitClient
import KitTranscript
import os
import SwiftUI
import Testing
import UIKit
@testable import Kit

/// Fixed images for galleries: each a solid colour, at a known size.
@MainActor final class FixtureGalleryImages: GalleryImageLoading {
    var sizes: [String: CGSize]
    var colors: [String: UIColor]
    var failing: Set<String> = []
    /// Files that stand in for an image's solid colour, such as an animated one.
    var files: [String: Data] = [:]
    private(set) var thumbnailRequests: [String: Int] = [:]
    private(set) var dataRequests: [String: Int] = [:]

    init(_ images: [(id: String, size: CGSize, color: UIColor)]) {
        sizes = Dictionary(uniqueKeysWithValues: images.map { ($0.id, $0.size) })
        colors = Dictionary(uniqueKeysWithValues: images.map { ($0.id, $0.color) })
    }

    func pixelSizes(_ images: [GalleryImage]) async -> [String: CGSize] { sizes.filter { id, _ in images.contains { $0.id == id } } }
    func cachedPixelSize(_ image: GalleryImage) -> CGSize? { sizes[image.id] }
    func cachedByteCount(_ image: GalleryImage) -> Int64? { 412_000 }
    func cachedThumbnail(_ image: GalleryImage, maxPixel: Int) -> CGImage? { nil }
    func thumbnail(_ image: GalleryImage, maxPixel: Int) async throws -> CGImage {
        thumbnailRequests[image.id] = max(thumbnailRequests[image.id] ?? 0, maxPixel)
        if failing.contains(image.id) { throw TranscriptAttachmentStore.Failure.notLoaded(image: true) }
        return Self.solid(colors[image.id] ?? .gray, size: CGSize(width: 8, height: 8))
    }
    func data(_ image: GalleryImage) async throws -> Data {
        dataRequests[image.id, default: 0] += 1
        if failing.contains(image.id) { throw TranscriptAttachmentStore.Failure.notLoaded(image: true) }
        if let file = files[image.id] { return file }
        let size = sizes[image.id].map { CGSize(width: ($0.width / 8).rounded(), height: ($0.height / 8).rounded()) } ?? CGSize(width: 8, height: 8)
        return UIImage(cgImage: Self.solid(colors[image.id] ?? .gray, size: size)).pngData() ?? Data()
    }

    static func solid(_ color: UIColor, size: CGSize) -> CGImage {
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(color.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        return context.makeImage()!
    }
}

/// Videos for galleries: each staged at once, or failing with `failure`.
@MainActor final class FixtureGalleryVideos: GalleryVideoLoading {
    var failure: (any Error)?
    private(set) var requests: [String] = []
    private(set) var players: [RecordingPlayer] = []

    func playable(_ video: GalleryImage,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> any GalleryPlayableVideo {
        requests.append(video.id)
        progress(5, 10)
        if let failure { throw failure }
        return FixturePlayableVideo { [weak self] in
            let player = RecordingPlayer()
            self?.players.append(player)
            return player
        }
    }
}

final class FixturePlayableVideo: GalleryPlayableVideo, @unchecked Sendable {
    private let make: @MainActor () -> AVPlayer
    init(make: @escaping @MainActor () -> AVPlayer) { self.make = make }
    @MainActor func makePlayer() -> AVPlayer { make() }
}

/// Videos staged only when `finish` is called, to end loads out of order.
@MainActor final class GatedGalleryVideos: GalleryVideoLoading {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var pending: Int { waiting.count }

    func playable(_ video: GalleryImage,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> any GalleryPlayableVideo {
        await withCheckedContinuation { waiting.append($0) }
        return FixturePlayableVideo { RecordingPlayer() }
    }

    func finish() { waiting.removeFirst().resume() }
}

/// A player that records being played and paused, without media.
final class RecordingPlayer: AVPlayer, @unchecked Sendable {
    private(set) var played = 0
    private(set) var paused = 0
    override func play() { played += 1 }
    override func pause() { paused += 1 }
}

/// Several images in a message or a batch of tool calls show as one
/// filmstrip, one image shows larger with its caption, and the viewer
/// swipes through them with a strip of thumbnails.
@MainActor struct ImageGalleryTests {
    static let screenshot = CGSize(width: 1440, height: 900)
    static let phone = CGSize(width: 1170, height: 2532)

    // MARK: Layout

    /// Tiles are 150 pt tall and as wide as their shape, from 48 to 400 pt;
    /// thumbnails 44 pt tall, from 30 to 88 pt wide.
    @Test func tilesTakeTheirImagesShapeWithinBounds() {
        #expect(FilmstripLayout.tileWidth(for: Self.screenshot) == 240)
        #expect(FilmstripLayout.tileWidth(for: Self.phone) == 69)
        #expect(FilmstripLayout.tileWidth(for: CGSize(width: 100, height: 2000)) == 48)
        #expect(FilmstripLayout.tileWidth(for: CGSize(width: 4000, height: 500)) == 400)
        #expect(FilmstripLayout.tileWidth(for: nil) == 240)
        #expect(FilmstripLayout.thumbnailWidth(for: Self.phone) == 30)
        #expect(FilmstripLayout.thumbnailWidth(for: Self.screenshot) == 70)
        #expect(FilmstripLayout.thumbnailWidth(for: CGSize(width: 4000, height: 500)) == 88)
    }

    /// A lone phone screenshot shows 148 × 320 pt; a small image at its own size.
    @Test func aLoneImageFitsWithin320PointsAndItsPixels() {
        #expect(FilmstripLayout.singleSize(for: Self.phone, width: 353) == CGSize(width: 148, height: 320))
        #expect(FilmstripLayout.singleSize(for: Self.screenshot, width: 353) == CGSize(width: 353, height: 221))
        #expect(FilmstripLayout.singleSize(for: CGSize(width: 64, height: 64), width: 353) == CGSize(width: 64, height: 64))
    }

    @Test func aMessagesLoadableImagesFormItsGalleryAndOtherFilesKeepCards() {
        let parts = TranscriptGalleries.split([
            TranscriptAttachment(id: "a", filename: "a.png", mediaType: "image/png", isImage: true),
            TranscriptAttachment(id: "log", filename: "crash.log", mediaType: "text/plain", isImage: false),
            TranscriptAttachment(id: nil, filename: "lost.png", mediaType: "image/png", isImage: true),
            TranscriptAttachment(id: "b", filename: "b.jpg", mediaType: "image/jpeg", isImage: false),
        ])
        #expect(parts.images.map(\.id) == ["a", "b"])
        #expect(parts.others.map(\.filename) == ["crash.log", "lost.png"])
    }

    /// A batch's show_image calls form one gallery in call order, each image
    /// with its call's caption; other tools' images stay with their calls.
    @Test func aBatchsShownImagesFormOneGalleryWithTheirCaptions() {
        func shown(_ id: String, caption: String?) -> ToolActivity {
            ToolActivity(id: id, name: "show_image", summary: "", output: "",
                         arguments: caption.map { #"{"path":"/tmp/x.png","caption":"\#($0)"}"# } ?? #"{"path":"/tmp/x.png"}"#,
                         failed: false, status: "Completed",
                         attachments: [TranscriptAttachment(id: "img-" + id, filename: id + ".png", mediaType: "image/png", isImage: true)])
        }
        let screenshot = ToolActivity(id: "s", name: "browser__screenshot", summary: "", output: "", arguments: "{}", failed: false,
                                      status: "Completed",
                                      attachments: [TranscriptAttachment(id: "img-s", filename: "s.png", mediaType: "image/png", isImage: true)])
        let images = TranscriptGalleries.shownImages([shown("one", caption: "Empty state"), screenshot, shown("two", caption: "  ")])
        #expect(images.map(\.id) == ["img-one", "img-two"])
        #expect(images.map(\.caption) == ["Empty state", nil])
    }

    /// An MP4 the server identifies joins its message's gallery where it
    /// arrived; other videos and unidentified files keep their cards.
    @Test func aMessagesVideosJoinItsGalleryInOrder() {
        let parts = TranscriptGalleries.split([
            TranscriptAttachment(id: "a", filename: "settings.png", mediaType: "image/png", isImage: true),
            TranscriptAttachment(id: "v", filename: "walkthrough.mp4", mediaType: "video/mp4", isImage: false),
            TranscriptAttachment(id: "mov", filename: "clip.mov", mediaType: "video/quicktime", isImage: false),
            TranscriptAttachment(id: nil, filename: "lost.mp4", mediaType: "video/mp4", isImage: false),
            TranscriptAttachment(id: "b", filename: "after.jpg", mediaType: "image/jpeg", isImage: true),
        ])
        #expect(parts.images.map(\.id) == ["a", "v", "b"])
        #expect(parts.images.map(\.kind) == [.image, .video, .image])
        #expect(parts.others.map(\.filename) == ["clip.mov", "lost.mp4"])
        #expect(TranscriptGalleries.describe(parts.images) == "3 images and videos")
        #expect(TranscriptGalleries.label(parts.images[1], index: 1, of: 3) == "Video 2 of 3, walkthrough.mp4")
    }

    /// A batch's show_image and show_video calls form one gallery in call order.
    @Test func aBatchsShownImagesAndVideosFormOneGallery() {
        let image = ToolActivity(id: "i", name: "show_image", summary: "", output: "", arguments: "{}", failed: false, status: "Completed",
                                 attachments: [TranscriptAttachment(id: "i", filename: "before.png", mediaType: "image/png", isImage: true)])
        let video = ToolActivity(id: "v", name: "show_video", summary: "", output: "", arguments: #"{"caption":"Walkthrough"}"#,
                                 failed: false, status: "Completed",
                                 attachments: [TranscriptAttachment(id: "v", filename: "walk.mp4", mediaType: "video/mp4", isImage: false)])
        let items = TranscriptGalleries.shownImages([video, image])
        #expect(items.map(\.id) == ["v", "i"])
        #expect(items.map(\.kind) == [.video, .image])
        #expect(items.first?.caption == "Walkthrough")
    }

    /// Opening the viewer at a video is its tile's Play, asked once;
    /// swiping through the gallery never starts one.
    @Test func onlyPlayStartsAVideo() {
        let items = [GalleryImage(id: "a", filename: "a.png"), GalleryImage(id: "v", filename: "v.mp4", kind: .video),
                     GalleryImage(id: "w", filename: "w.mp4", kind: .video)]
        let opened = ImageGallery(images: items, index: 1)
        // The viewer selecting the item it opened on keeps the request.
        opened.select(1)
        #expect(!opened.takePlayRequest("w"))
        #expect(opened.takePlayRequest("v"))
        #expect(!opened.takePlayRequest("v"))

        let swiped = ImageGallery(images: items, index: 1)
        swiped.step(1)
        #expect(!swiped.takePlayRequest("w") && !swiped.takePlayRequest("v"))
        #expect(!ImageGallery(images: items, index: 0).takePlayRequest("a"))
    }

    /// The viewer decodes the images beside a video, never the video, which
    /// its page stages for the player while it's shown.
    @Test func theViewerNeverFetchesAVideoAsAnImage() async throws {
        let loader = FixtureGalleryImages([("a", Self.screenshot, .black), ("b", Self.screenshot, .black)])
        let images = [GalleryImage(id: "a", filename: "a.png"), GalleryImage(id: "v", filename: "v.mp4", kind: .video),
                      GalleryImage(id: "b", filename: "b.png")]
        let pages = ViewerPages(images: images, loader: loader)
        pages.keep(around: 1)
        try await Self.wait { pages.picture(images[0]).image != nil && pages.picture(images[2]).image != nil }
        #expect(loader.dataRequests == ["a": 1, "b": 1])
        #expect(loader.thumbnailRequests["v"] == nil)
    }

    /// A shown video is staged, played only when Play asked, and paused and
    /// let go when it's left; without a loader it says it's unavailable.
    @Test func aVideosPlayerIsStagedPlayedAndLetGo() async {
        let video = GalleryImage(id: "v", filename: "v.mp4", kind: .video)
        let videos = FixtureGalleryVideos()
        let playback = GalleryVideoPlayback()

        await playback.load(video, from: videos, play: false)
        #expect(playback.phase == .ready && videos.requests == ["v"])
        #expect(videos.players.first?.played == 0)

        await playback.load(video, from: videos, play: true)
        #expect(videos.players.first?.paused == 1)
        #expect(videos.players.last?.played == 1)
        playback.release()
        #expect(playback.phase == .idle && playback.player == nil)
        #expect(videos.players.last?.paused == 1)

        videos.failure = VideoPlaybackFile.Failure.tooLarge
        await playback.load(video, from: videos, play: true)
        #expect(playback.phase == .failed("Video exceeds the 64 MiB playback limit.") && playback.player == nil)

        await playback.load(video, from: nil, play: true)
        #expect(playback.phase == .failed(GalleryVideoPlayback.unavailable))
        #expect(GalleryVideoPage.progress(written: 8_000_000, total: 18_000_000) == "Preparing video… 8 MB of 18 MB")
    }

    /// A load that `release` or a later load replaced changes nothing when
    /// it ends, so it can't hide the player that replaced it.
    @Test func aReplacedVideoLoadLeavesTheCurrentPlayer() async throws {
        let video = GalleryImage(id: "v", filename: "v.mp4", kind: .video)
        let gated = GatedGalleryVideos()
        let playback = GalleryVideoPlayback()
        let stale = Task { await playback.load(video, from: gated, play: true) }
        for _ in 0..<100 where gated.pending == 0 { try await Task.sleep(for: .milliseconds(5)) }
        playback.release()
        await playback.load(video, from: FixtureGalleryVideos(), play: false)
        #expect(playback.phase == .ready)
        let current = playback.player
        gated.finish()
        await stale.value
        #expect(playback.phase == .ready && playback.player === current)
        playback.release()
        #expect(playback.phase == .idle && playback.player == nil)
    }

    @Test func aGalleryStepsWithinItsEnds() {
        let gallery = ImageGallery(images: ["a", "b", "c"].map { GalleryImage(id: $0, filename: $0) }, index: 1)
        gallery.step(1)
        #expect(gallery.current.id == "c" && !gallery.hasNext)
        gallery.step(5)
        #expect(gallery.index == 2)
        gallery.select(-3)
        #expect(gallery.current.id == "a" && !gallery.hasPrevious)
    }

    /// The viewer decodes a 24 MP photo at 4096 px on its longer side, and a
    /// small image whole.
    @Test func theViewerDecodesWithinItsSize() throws {
        let photo = try #require(UIImage(cgImage: FixtureGalleryImages.solid(.red, size: CGSize(width: 6000, height: 4000))).jpegData(compressionQuality: 0.5))
        let decoded = try #require(ViewerPage.decode(photo))
        #expect(decoded.size == CGSize(width: 4096, height: 2731))
        let small = try #require(UIImage(cgImage: FixtureGalleryImages.solid(.red, size: CGSize(width: 40, height: 30))).pngData())
        #expect(try #require(ViewerPage.decode(small)).size == CGSize(width: 40, height: 30))
    }

    /// The viewer keeps the shown image and one either side decoded, so a
    /// swipe lands on a picture already made, and releases the rest.
    @Test func theViewerKeepsTheShownImageAndItsNeighboursDecoded() async throws {
        let ids = ["a", "b", "c", "d", "e"]
        let loader = FixtureGalleryImages(ids.map { ($0, Self.screenshot, UIColor.black) })
        let images = ids.map { GalleryImage(id: $0, filename: $0 + ".png") }
        let pages = ViewerPages(images: images, loader: loader)
        func decoded() -> [String] { images.filter { pages.picture($0).image != nil }.map(\.id) }

        #expect(pages.kept(around: 0) == ["a", "b"])
        #expect(pages.kept(around: 2) == ["b", "c", "d"])
        #expect(pages.kept(around: 4) == ["d", "e"])

        pages.keep(around: 0)
        try await Self.wait { decoded() == ["a", "b"] }
        #expect(decoded() == ["a", "b"])
        #expect(pages.picture(images[0]).image?.size == CGSize(width: 180, height: 113))

        // Moving two on decodes c and d beside it, and releases a.
        pages.keep(around: 2)
        #expect(decoded() == ["b"])
        try await Self.wait { decoded() == ["b", "c", "d"] }
        #expect(decoded() == ["b", "c", "d"])
        // b was kept, not decoded again.
        #expect(loader.dataRequests == ["a": 1, "b": 1, "c": 1, "d": 1])
    }

    /// An image the viewer can't load says why, and Retry loads it again.
    @Test func aViewerImageThatFailsIsTriedAgain() async throws {
        let loader = FixtureGalleryImages([("a", Self.screenshot, .black)])
        loader.failing = ["a"]
        let image = GalleryImage(id: "a", filename: "a.png")
        let pages = ViewerPages(images: [image], loader: loader)
        pages.keep(around: 0)
        try await Self.wait { pages.picture(image).failure != nil }
        #expect(pages.picture(image).failure != nil && pages.picture(image).image == nil)
        // Keeping it again doesn't retry on its own.
        pages.keep(around: 0)
        #expect(loader.dataRequests["a"] == 1)
        loader.failing = []
        pages.retry(image)
        try await Self.wait { pages.picture(image).image != nil }
        #expect(pages.picture(image).failure == nil && pages.picture(image).image != nil)
    }

    /// Swiping quickly past many images decodes one at a time, skipping
    /// those passed before their turn, and ends with only the shown image
    /// and its neighbours decoded.
    @Test func quickSwipesDecodeOneImageAtATime() async throws {
        let ids = (0..<8).map { "i\($0)" }
        let loader = FixtureGalleryImages(ids.map { ($0, Self.screenshot, UIColor.black) })
        let images = ids.map { GalleryImage(id: $0, filename: $0 + ".png") }
        let decodes = DecodeCounter()
        let pages = ViewerPages(images: images, loader: loader, decode: { data in
            decodes.begin()
            defer { decodes.end() }
            Thread.sleep(forTimeInterval: 0.03)
            return ViewerPage.decode(data)
        })
        func decoded() -> [String] { images.filter { pages.picture($0).image != nil }.map(\.id) }

        for index in images.indices {
            pages.keep(around: index)
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Self.wait { decoded() == ["i6", "i7"] }
        #expect(decoded() == ["i6", "i7"])
        #expect(decodes.most == 1)

        pages.stop()
        #expect(decoded() == [])
    }

    /// Moving to another image redraws only the page that was shown and the
    /// one now shown: a page is equal to itself until its image, picture or
    /// whether it's shown changes.
    @Test func aViewerPageChangesOnlyWithWhatItShows() {
        let images = ["a", "b"].map { GalleryImage(id: $0, filename: $0 + ".png") }
        let pages = ViewerPages(images: images, loader: nil)
        func page(_ index: Int, shown: Bool) -> ViewerPage {
            ViewerPage(image: images[index], picture: pages.picture(images[index]), shown: shown, pages: pages,
                       place: "\(index + 1) of 2", adjust: { _ in })
        }
        #expect(page(0, shown: true) == page(0, shown: true))
        #expect(page(0, shown: true) != page(0, shown: false))
        #expect(page(0, shown: false) != page(1, shown: false))
        #expect(page(0, shown: true) != ViewerPage(image: images[0], picture: pages.picture(images[0]), shown: true,
                                                    pages: ViewerPages(images: images, loader: nil), place: "1 of 2", adjust: { _ in }))
    }

    /// Waits up to two seconds for `done`.
    static func wait(_ done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// A size request that fails is asked again; callers asking while one
    /// is under way share it.
    @Test func sizesThatFailToResolveAreAskedAgain() async {
        let client = SizeFixtureClient()
        let images = TranscriptImages(store: TranscriptAttachmentStore(client: client, session: "s"))
        let gallery = [GalleryImage(id: "a", filename: "a.png")]
        await client.fail(true)
        #expect(await images.pixelSizes(gallery).isEmpty)
        await client.fail(false)
        async let first = images.pixelSizes(gallery)
        async let second = images.pixelSizes(gallery)
        let (one, two) = await (first, second)
        #expect(one["a"] == CGSize(width: 1440, height: 900) && two["a"] == one["a"])
        #expect(await client.requests == 2)
        _ = await images.pixelSizes(gallery)
        #expect(await client.requests == 2)
    }

    /// However large a tile asks for, a thumbnail is decoded at most 2048
    /// pixels on its longer side.
    @Test func aThumbnailIsDecodedAt2048PixelsAtMost() async throws {
        let client = SizeFixtureClient()
        let panorama = try #require(UIImage(cgImage: FixtureGalleryImages.solid(.red, size: CGSize(width: 8000, height: 1000))).pngData())
        await client.serve(panorama)
        let images = TranscriptImages(store: TranscriptAttachmentStore(client: client, session: "s"))
        let decoded = try await images.thumbnail(GalleryImage(id: "a", filename: "a.png"), maxPixel: 9000)
        #expect(decoded.width == 2048 && decoded.height == 256)
        #expect(images.cachedThumbnail(GalleryImage(id: "a", filename: "a.png"), maxPixel: 9000) != nil)
    }

    // MARK: Presentation

    private func render(_ view: some View, loader: FixtureGalleryImages, size: CGSize) async throws -> UIImage {
        try await AskRowLayoutTests.render(view.environment(\.transcriptImages, loader)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).ignoresSafeArea(), size: size)
    }

    /// Waits for the tiles to load, rendering until `done` holds.
    private func rendered(_ view: some View, loader: FixtureGalleryImages, size: CGSize,
                          until done: (UIImage) -> Bool) async throws -> UIImage {
        var image = try await render(view, loader: loader, size: size)
        for _ in 0..<10 where !done(image) { image = try await render(view, loader: loader, size: size) }
        return image
    }

    /// A screenshot, a phone screenshot and a screenshot in a 353 pt column:
    /// 240, 69 and the rest of the column, 6 pt apart, all 150 pt tall.
    @Test func aFilmstripLaysTilesOutByShape() async throws {
        @Namespace var zoom
        let loader = FixtureGalleryImages([("a", Self.screenshot, .systemRed), ("b", Self.phone, .systemGreen),
                                           ("c", Self.screenshot, .systemBlue)])
        let images = ["a", "b", "c"].map { GalleryImage(id: $0, filename: $0 + ".png") }
        let image = try await rendered(TranscriptFilmstrip(images: images, zoom: zoom) { _ in }.frame(width: 353),
                                       loader: loader, size: CGSize(width: 353, height: 200)) {
            AskRowLayoutTests.runs($0, y: 75).count == 3 && loader.thumbnailRequests["a"] != nil
        }
        let runs = AskRowLayoutTests.runs(image, y: 75)
        #expect(runs.count == 3, "runs \(runs)")
        let expected: [ClosedRange<CGFloat>] = [0...240, 246...315, 321...353]
        for (run, want) in zip(runs, expected) {
            #expect(abs(run.lowerBound - want.lowerBound) <= 1 && abs(run.upperBound - want.upperBound) <= 1, "runs \(runs)")
        }
        // Nothing is painted below the strip's 150 pt.
        #expect(AskRowLayoutTests.runs(image, y: 155).isEmpty)
        // Tiles decode at their size on a 2× or 3× screen, not 1200 px.
        #expect(loader.thumbnailRequests["a"].map { $0 <= 720 } == true, "\(loader.thumbnailRequests)")
    }

    /// Under a batch the strip runs from the column's start to the screen's
    /// right edge, where the next tile is cut.
    @Test func aBatchsFilmstripRunsToTheScreensEdge() async throws {
        @Namespace var zoom
        let loader = FixtureGalleryImages(["a", "b", "c"].map { ($0, Self.screenshot, UIColor.black) })
        let images = ["a", "b", "c"].map { GalleryImage(id: $0, filename: $0 + ".png") }
        let image = try await rendered(TranscriptFilmstrip(images: images, bleed: 20, zoom: zoom) { _ in }
                                        .padding(.horizontal, 20).frame(width: 393),
                                       loader: loader, size: CGSize(width: 393, height: 200)) { AskRowLayoutTests.runs($0, y: 75).count == 2 }
        let runs = AskRowLayoutTests.runs(image, y: 75)
        #expect(runs.count == 2, "runs \(runs)")
        #expect(abs((runs.first?.lowerBound ?? 0) - 20) <= 1 && abs((runs.first?.upperBound ?? 0) - 260) <= 1, "runs \(runs)")
        #expect(abs((runs.last?.lowerBound ?? 0) - 266) <= 1 && abs((runs.last?.upperBound ?? 0) - 393) <= 1, "runs \(runs)")
    }

    /// A lone phone screenshot shows 148 × 320 pt, with its caption 6 pt under it.
    @Test func aLoneImageShowsLargerWithItsCaption() async throws {
        @Namespace var zoom
        let loader = FixtureGalleryImages([("a", Self.phone, .systemRed)])
        let view = TranscriptSingleImage(image: GalleryImage(id: "a", filename: "sheet.png", caption: "Dark appearance"), zoom: zoom) {}
            .frame(width: 353)
        let image = try await rendered(view, loader: loader, size: CGSize(width: 353, height: 400)) {
            AskRowLayoutTests.runs($0, y: 160).count == 1
        }
        let tile = try #require(AskRowLayoutTests.runs(image, y: 160).first)
        #expect(abs(tile.lowerBound) <= 1 && abs(tile.upperBound - 148) <= 1, "tile \(tile)")
        #expect(AskRowLayoutTests.runs(image, y: 318).first.map { $0.upperBound >= 147 } == true)
        // The caption's line sits under the image, as wide as its text.
        let caption = AskRowLayoutTests.runs(image, y: 334)
        let width = ceil(("Dark appearance" as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 13)]).width)
        #expect(!caption.isEmpty && abs(caption.last!.upperBound - width) <= 3, "caption \(caption), width \(width)")
    }

    /// A lone panorama is fitted to the 353 pt column and decoded at that
    /// size, not at its height of 320 pt.
    @Test func aLonePanoramaFitsTheColumn() async throws {
        @Namespace var zoom
        let loader = FixtureGalleryImages([("a", CGSize(width: 8000, height: 1000), .black)])
        let view = TranscriptSingleImage(image: GalleryImage(id: "a", filename: "wide.png"), zoom: zoom) {}
            .frame(width: 353)
        let image = try await rendered(view, loader: loader, size: CGSize(width: 353, height: 200)) {
            Self.pixel($0, x: 100, y: 20).map { $0.brightness < 0.1 } == true
        }
        let tile = try #require(AskRowLayoutTests.runs(image, y: 20).first)
        #expect(abs(tile.lowerBound) <= 1 && abs(tile.upperBound - 353) <= 1, "tile \(tile)")
        // 353 × 44 pt, so the name sits under it at 50 pt and nothing past.
        #expect(Self.pixel(image, x: 100, y: 42).map { $0.brightness < 0.1 } == true)
        #expect(Self.pixel(image, x: 100, y: 46).map { $0.brightness > 0.9 } == true)
        #expect(loader.thumbnailRequests["a"].map { $0 <= 353 * 3 } == true, "\(loader.thumbnailRequests)")
    }

    /// A screenshot then a video in a 600 pt column: the video's tile takes
    /// the 16:10 placeholder's 240 pt with Play in the accent at its centre,
    /// and isn't fetched.
    @Test func aVideoTileShowsPlayWithoutFetchingTheVideo() async throws {
        @Namespace var zoom
        let loader = FixtureGalleryImages([("a", Self.screenshot, .black)])
        let images = [GalleryImage(id: "a", filename: "settings.png"),
                      GalleryImage(id: "v", filename: "walkthrough.mp4", mediaType: "video/mp4", kind: .video)]
        let image = try await rendered(TranscriptFilmstrip(images: images, zoom: zoom) { _ in }.frame(width: 600),
                                       loader: loader, size: CGSize(width: 600, height: 200)) {
            Self.pixel($0, x: 100, y: 75).map { $0.brightness < 0.1 } == true
        }
        let runs = AskRowLayoutTests.runs(image, y: 10)
        #expect(runs.count == 2, "runs \(runs)")
        #expect(abs((runs.last?.lowerBound ?? 0) - 246) <= 1 && abs((runs.last?.upperBound ?? 0) - 486) <= 1, "runs \(runs)")
        let play = stride(from: 50, through: 80, by: 1).contains { y in
            stride(from: 354, through: 378, by: 1).contains { x in
                Self.pixel(image, x: CGFloat(x), y: CGFloat(y)).map { pixel in
                    var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
                    pixel.color.getRed(&red, green: &green, blue: &blue, alpha: nil)
                    return blue > 0.7 && red < 0.4
                } == true
            }
        }
        #expect(play, "no Play in the accent at the video tile's centre")
        #expect(loader.thumbnailRequests["v"] == nil && loader.dataRequests["v"] == nil, "\(loader.thumbnailRequests)")
    }

    /// A tile that fails keeps its 240 pt and says so with Retry; the next
    /// tile starts after the gap.
    @Test func aFailedTileKeepsItsSizeAndOffersRetry() async throws {
        @Namespace var zoom
        let loader = FixtureGalleryImages([("a", Self.screenshot, .systemRed), ("b", Self.screenshot, .black)])
        loader.failing = ["a"]
        let images = ["a", "b"].map { GalleryImage(id: $0, filename: $0 + ".png") }
        let image = try await rendered(TranscriptFilmstrip(images: images, zoom: zoom) { _ in }.frame(width: 353),
                                       loader: loader, size: CGSize(width: 353, height: 200)) {
            Self.pixel($0, x: 300, y: 5).map { $0.brightness < 0.1 } == true
        }
        // The failed tile's raised fill spans its 240 pt; the black tile follows.
        let fill = try #require(Self.pixel(image, x: 230, y: 5))
        #expect(fill.brightness > 0.9 && fill.brightness < 0.99, "fill \(fill)")
        #expect(try #require(Self.pixel(image, x: 250, y: 5)).brightness < 0.1)
        // Its message, then Retry in the accent, sit in the middle of the tile.
        #expect(stride(from: 40, through: 200, by: 1).contains { Self.pixel(image, x: CGFloat($0), y: 76).map { $0.brightness < 0.6 } == true })
        #expect(stride(from: 100, through: 140, by: 1).contains { x in
            Self.pixel(image, x: CGFloat(x), y: 97).map { pixel in
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
                pixel.color.getRed(&red, green: &green, blue: &blue, alpha: nil)
                return blue > 0.7 && red < 0.4
            } == true
        })
    }

    /// The viewer's strip rings the image shown with white, and the ring
    /// follows a swipe to the next.
    @Test func theViewerRingsTheImageShown() async throws {
        let loader = FixtureGalleryImages([("a", Self.phone, .darkGray), ("b", Self.phone, .darkGray), ("c", Self.screenshot, .darkGray)])
        let gallery = ImageGallery(images: ["a", "b", "c"].map { GalleryImage(id: $0, filename: $0 + ".png") }, index: 0)
        let view = ViewerFooter(gallery: gallery, loader: loader) { _ in }.background(.black).frame(width: 393)
        // Thumbnails 30, 30 and 70 pt wide, 6 pt apart: 142 pt centred in
        // 393, so they start at 125.5; each ring sits 3 pt outside its thumbnail.
        func ringed(_ image: UIImage) -> [Bool] {
            [125.5, 161.5, 197.5].map { x in Self.pixel(image, x: x - 2, y: 12 + 25).map { $0.brightness > 0.95 } ?? false }
        }
        var image = try await render(view, loader: loader, size: CGSize(width: 393, height: 80))
        #expect(ringed(image) == [true, false, false], "rings \(ringed(image))")
        gallery.select(1)
        image = try await render(view, loader: loader, size: CGSize(width: 393, height: 80))
        #expect(ringed(image) == [false, true, false], "rings \(ringed(image))")
    }

    static func pixel(_ image: UIImage, x: CGFloat, y: CGFloat) -> (brightness: CGFloat, color: UIColor)? {
        guard let cg = image.cgImage else { return nil }
        let scale = CGFloat(cg.width) / image.size.width
        let px = Int(x * scale), py = Int(y * scale)
        guard px >= 0, py >= 0, px < cg.width, py < cg.height else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(cg, in: CGRect(x: -px, y: py - cg.height + 1, width: cg.width, height: cg.height))
        let color = UIColor(red: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255, blue: CGFloat(pixel[2]) / 255, alpha: 1)
        return ((CGFloat(pixel[0]) + CGFloat(pixel[1]) + CGFloat(pixel[2])) / 765, color)
    }
}

private actor SizeFixtureClient: AttachmentClient {
    nonisolated let serverID = "sizes"
    nonisolated let isDemo = false
    var failing = false
    var requests = 0
    var content = Data()
    func fail(_ value: Bool) { failing = value }
    func serve(_ data: Data) { content = data }
    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
    func resolveAttachments(_ session: String, ids: [String]) async throws -> WireAttachmentResolution {
        requests += 1
        try await Task.sleep(for: .milliseconds(20))
        if failing { throw ClientError.disconnected }
        return .init(attachments: ids.map { .init(id: $0, sessionId: session, filename: "\($0).png", mediaType: "image/png",
            size: 100, sha256: "", createdAt: "now", width: 1440, height: 900) }, missingAttachmentIds: [])
    }
    func attachmentContent(_ session: String, info: WireAttachmentInfo) async throws -> Data { content }
}

/// Counts decodes under way at once, and the most there were.
private final class DecodeCounter: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (now: 0, most: 0))

    var most: Int { state.withLock { $0.most } }
    func begin() { state.withLock { $0.now += 1; $0.most = max($0.most, $0.now) } }
    func end() { state.withLock { $0.now -= 1 } }
}
