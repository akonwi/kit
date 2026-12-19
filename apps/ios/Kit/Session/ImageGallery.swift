import AVFoundation
import CoreGraphics
import Foundation
import KitClient
import KitConversationUI
import KitTranscript
import Observation

/// One item in a gallery, whatever showed it: an image or a video
/// attachment by its ID. A gallery keeps its items in the order they
/// arrived, whatever their kind.
struct GalleryImage: Hashable, Sendable, Identifiable {
    let id: String
    let filename: String
    var mediaType: String? = nil
    /// Said under the item, such as a show_image caption.
    var caption: String? = nil
    var kind: GalleryMediaKind = .image

    var isVideo: Bool { kind == .video }
}

/// What a gallery item is, which decides how its tile and viewer show it.
enum GalleryMediaKind: Hashable, Sendable {
    /// Decoded for its tile and shown in the zoomable viewer.
    case image
    /// Never fetched for its tile; played in the native player once shown.
    case video

    /// The video types the native player plays: MP4 alone, for now.
    static let videoMediaTypes: Set<String> = ["video/mp4"]

    /// The kind of a transcript attachment, or nil for a file that keeps
    /// its card. Only an attachment the server identifies can join.
    init?(_ attachment: TranscriptAttachment) {
        guard let id = attachment.id, !id.isEmpty else { return nil }
        let type = attachment.mediaType.map(Self.essence)
        if attachment.isImage || type?.hasPrefix("image/") == true {
            self = .image
        } else if let type, Self.videoMediaTypes.contains(type) {
            self = .video
        } else {
            return nil
        }
    }

    /// "video/mp4" from "Video/MP4; codecs=avc1".
    private static func essence(_ mediaType: String) -> String {
        mediaType.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
    }
}

/// A video staged where the native player can seek it, such as
/// `VideoPlaybackFile`. Whoever holds it keeps its copy alive.
protocol GalleryPlayableVideo: AnyObject, Sendable {
    @MainActor func makePlayer() -> AVPlayer
}

extension VideoPlaybackFile: GalleryPlayableVideo {}

/// Where a gallery's videos come from. A video is staged only when the
/// viewer shows it, never for a tile, and the copy is let go when the
/// viewer moves on.
@MainActor protocol GalleryVideoLoading: AnyObject {
    /// A private copy of the video the player can seek. `progress` reports
    /// the bytes written and, once known, the total.
    func playable(_ video: GalleryImage,
                  progress: @escaping @Sendable (_ written: Int64, _ total: Int64?) -> Void) async throws -> any GalleryPlayableVideo
}

/// Where a gallery's pictures come from. Tiles ask for small decodes; the
/// viewer asks for larger ones. Implementations cache within their own bounds.
@MainActor protocol GalleryImageLoading: AnyObject {
    /// Images' sizes in pixels, by ID, for those the server reports.
    func pixelSizes(_ images: [GalleryImage]) async -> [String: CGSize]
    /// A size already known, without waiting.
    func cachedPixelSize(_ image: GalleryImage) -> CGSize?
    /// The file's size in bytes, once known.
    func cachedByteCount(_ image: GalleryImage) -> Int64?
    /// The image decoded to at most `maxPixel` on its longer side.
    func thumbnail(_ image: GalleryImage, maxPixel: Int) async throws -> CGImage
    /// A thumbnail already decoded at least that large, without waiting.
    func cachedThumbnail(_ image: GalleryImage, maxPixel: Int) -> CGImage?
    /// The image's file.
    func data(_ image: GalleryImage) async throws -> Data
}

extension GalleryImageLoading {
    /// The image's frames and timing, read from its file, or nil for a
    /// still image. An image whose type can't animate isn't fetched for it.
    func animation(_ image: GalleryImage) async throws -> AnimatedImage? {
        guard !image.isVideo, AnimatedImage.mayAnimate(mediaType: image.mediaType, filename: image.filename) else { return nil }
        let data = try await data(image)
        try Task.checkCancellation()
        return await AnimatedImage.read(data)
    }
}

/// The items one viewer steps through, and which it shows.
@MainActor @Observable
final class ImageGallery {
    let images: [GalleryImage]
    private(set) var index: Int
    /// The video Play asked for, which starts once it's ready. Opening the
    /// viewer at a video is its tile's Play; moving to another item clears
    /// the request, so swiping through the gallery never starts one.
    @ObservationIgnored private(set) var playRequest: String?

    init(images: [GalleryImage], index: Int = 0) {
        precondition(!images.isEmpty, "A gallery holds at least one image")
        self.images = images
        self.index = min(max(0, index), images.count - 1)
        playRequest = current.isVideo ? current.id : nil
    }

    var current: GalleryImage { images[index] }
    var hasPrevious: Bool { index > 0 }
    var hasNext: Bool { index < images.count - 1 }

    /// Shows the item at `index`, kept within the gallery.
    func select(_ index: Int) {
        let index = min(max(0, index), images.count - 1)
        if index != self.index { playRequest = nil }
        self.index = index
    }

    /// Moves by `delta` items, stopping at either end.
    func step(_ delta: Int) { select(index + delta) }

    /// Whether Play asked for `id`, answering once.
    func takePlayRequest(_ id: String) -> Bool {
        guard playRequest == id else { return false }
        playRequest = nil
        return true
    }
}

/// One shown video's player: staged through the viewer's video loader,
/// then played in the native player. `release` pauses it and lets its
/// player and copy go, as leaving the video or closing the viewer does.
@MainActor @Observable
final class GalleryVideoPlayback {
    enum Phase: Equatable {
        case idle
        case preparing(written: Int64, total: Int64?)
        case failed(String)
        case ready
    }

    private(set) var phase: Phase = .idle
    private(set) var player: AVPlayer?
    @ObservationIgnored private var file: (any GalleryPlayableVideo)?
    /// The current load; a load that a later one or `release` replaced
    /// changes nothing when it ends.
    @ObservationIgnored private var generation = 0

    /// Why a video can't be staged without a loader.
    static let unavailable = "Video unavailable"

    /// Stages `video` and makes its player, playing it when `play` holds.
    /// Cancelling leaves nothing staged.
    func load(_ video: GalleryImage, from loader: (any GalleryVideoLoading)?, play: Bool) async {
        release()
        let generation = generation
        guard let loader else { phase = .failed(Self.unavailable); return }
        phase = .preparing(written: 0, total: nil)
        do {
            let staged = try await loader.playable(video) { [weak self] written, total in
                Task { @MainActor in
                    guard let self, self.generation == generation, case .preparing = self.phase else { return }
                    self.phase = .preparing(written: written, total: total)
                }
            }
            try Task.checkCancellation()
            guard self.generation == generation else { return }
            file = staged
            let player = staged.makePlayer()
            self.player = player
            phase = .ready
            if play { player.play() }
        } catch {
            guard self.generation == generation else { return }
            phase = error is CancellationError || Task.isCancelled ? .idle : .failed(error.localizedDescription)
        }
    }

    /// Pauses the player without letting it go, as leaving the app does.
    func pause() { player?.pause() }

    func release() {
        generation += 1
        player?.pause()
        player = nil
        file = nil
        phase = .idle
    }
}

/// A transcript's videos for its galleries' player: each staged through
/// the session's authenticated attachment transport into a private copy,
/// checked before the player sees it.
@MainActor final class TranscriptVideos: GalleryVideoLoading {
    let store: TranscriptAttachmentStore

    init(store: TranscriptAttachmentStore) { self.store = store }

    func playable(_ video: GalleryImage,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> any GalleryPlayableVideo {
        let client = store.client, session = store.session, id = video.id
        return try await VideoPlaybackFile.prepare { url in
            try await client.videoContent(session, attachmentID: id, to: url)
        }
    }
}

/// The filmstrip's and viewer's measurements. Tiles share a height and
/// take the width their image's shape gives them, within bounds.
enum FilmstripLayout {
    static let height: CGFloat = 150
    static let spacing: CGFloat = 6
    static let minimumTileWidth: CGFloat = 48
    static let maximumTileWidth: CGFloat = 400
    /// The shape a tile takes before its image's size is known.
    static let placeholderAspect: CGFloat = 16.0 / 10.0
    /// The tallest a lone image is shown.
    static let singleMaximumHeight: CGFloat = 320
    /// The viewer's thumbnails: one height, widths by shape within bounds.
    static let thumbnailHeight: CGFloat = 44
    static let minimumThumbnailWidth: CGFloat = 30
    static let maximumThumbnailWidth: CGFloat = 88

    static func aspect(_ size: CGSize?) -> CGFloat {
        size.flatMap { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : nil } ?? placeholderAspect
    }

    /// A tile's width for an image of `size` pixels, or the placeholder's.
    static func tileWidth(for size: CGSize?) -> CGFloat {
        min(max((height * aspect(size)).rounded(), minimumTileWidth), maximumTileWidth)
    }

    /// A viewer thumbnail's width for an image of `size` pixels.
    static func thumbnailWidth(for size: CGSize?) -> CGFloat {
        min(max((thumbnailHeight * aspect(size)).rounded(), minimumThumbnailWidth), maximumThumbnailWidth)
    }

    /// A lone image's size: within `width` and the maximum height, keeping
    /// its shape and never larger than its pixels. Before its size is known
    /// it takes the placeholder's shape at the maximum height.
    static func singleSize(for size: CGSize?, width: CGFloat) -> CGSize {
        guard let size, size.width > 0, size.height > 0 else {
            let height = min(singleMaximumHeight, (width / placeholderAspect).rounded())
            return CGSize(width: (height * placeholderAspect).rounded(), height: height)
        }
        let scale = min(1, width / size.width, singleMaximumHeight / size.height)
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    /// The pixels a picture `points` long on its longer side needs at `scale`.
    static func decodePixels(points: CGFloat, scale: CGFloat) -> Int { Int((points * max(1, scale)).rounded(.up)) }
}

/// Which images and videos form a gallery, from what the transcript holds.
enum TranscriptGalleries {
    /// The tools whose calls present their attachments as one gallery.
    static let presentingTools: Set<String> = ["show_image", "show_video"]

    /// A message's image and video attachments that can be loaded, in
    /// order, and the attachments that keep their cards.
    static func split(_ attachments: [TranscriptAttachment]) -> (images: [GalleryImage], others: [TranscriptAttachment]) {
        var images: [GalleryImage] = [], others: [TranscriptAttachment] = []
        for attachment in attachments {
            if let item = item(attachment) { images.append(item) } else { others.append(attachment) }
        }
        return (images, others)
    }

    /// The images and videos a batch's presenting calls showed, in call
    /// order, each with the call's caption.
    static func shownImages(_ tools: [ToolActivity]) -> [GalleryImage] {
        tools.filter { presentingTools.contains($0.name) }.flatMap { tool in
            let caption = Self.caption(tool.arguments)
            return (tool.attachments ?? []).compactMap { item($0, caption: caption) }
        }
    }

    /// An attachment as a gallery item, or nil for one that keeps its card.
    static func item(_ attachment: TranscriptAttachment, caption: String? = nil) -> GalleryImage? {
        guard let kind = GalleryMediaKind(attachment), let id = attachment.id else { return nil }
        return GalleryImage(id: id, filename: attachment.filename, mediaType: attachment.mediaType, caption: caption, kind: kind)
    }

    /// "3 images", "2 videos", or "3 images and videos", for VoiceOver.
    static func describe(_ items: [GalleryImage]) -> String {
        let videos = items.filter(\.isVideo).count
        if videos == 0 { return "\(items.count) images" }
        if videos == items.count { return "\(items.count) videos" }
        return "\(items.count) images and videos"
    }

    /// What VoiceOver calls an item: "Image, a.png" or "Video 2 of 3, b.mp4".
    static func label(_ item: GalleryImage, index: Int, of count: Int) -> String {
        let kind = item.isVideo ? "Video" : "Image"
        return count > 1 ? "\(kind) \(index + 1) of \(count), \(item.filename)" : "\(kind), \(item.filename)"
    }

    /// A presenting call's caption argument, when it has a non-empty one.
    static func caption(_ arguments: String?) -> String? {
        guard let data = arguments?.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let caption = (object["caption"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !caption.isEmpty else { return nil }
        return caption
    }
}
