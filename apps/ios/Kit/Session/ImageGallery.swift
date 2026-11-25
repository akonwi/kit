import CoreGraphics
import Foundation
import KitClient
import KitTranscript
import Observation

/// One image in a gallery, whatever showed it: an attachment by its ID.
struct GalleryImage: Hashable, Sendable, Identifiable {
    let id: String
    let filename: String
    var mediaType: String? = nil
    /// Said under the image, such as a show_image caption.
    var caption: String? = nil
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

/// The images one viewer steps through, and which it shows.
@MainActor @Observable
final class ImageGallery {
    let images: [GalleryImage]
    private(set) var index: Int

    init(images: [GalleryImage], index: Int = 0) {
        precondition(!images.isEmpty, "A gallery holds at least one image")
        self.images = images
        self.index = min(max(0, index), images.count - 1)
    }

    var current: GalleryImage { images[index] }
    var hasPrevious: Bool { index > 0 }
    var hasNext: Bool { index < images.count - 1 }

    /// Shows the image at `index`, kept within the gallery.
    func select(_ index: Int) { self.index = min(max(0, index), images.count - 1) }

    /// Moves by `delta` images, stopping at either end.
    func step(_ delta: Int) { select(index + delta) }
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

/// Which images form a gallery, from what the transcript holds.
enum TranscriptGalleries {
    /// A message's image attachments that can be loaded, in order, and the
    /// attachments that keep their cards.
    static func split(_ attachments: [TranscriptAttachment]) -> (images: [GalleryImage], others: [TranscriptAttachment]) {
        var images: [GalleryImage] = [], others: [TranscriptAttachment] = []
        for attachment in attachments {
            let image = attachment.isImage || attachment.mediaType?.hasPrefix("image/") == true
            if image, let id = attachment.id, !id.isEmpty {
                images.append(GalleryImage(id: id, filename: attachment.filename, mediaType: attachment.mediaType))
            } else {
                others.append(attachment)
            }
        }
        return (images, others)
    }

    /// The images a batch's show_image calls presented, in call order, each
    /// with the call's caption.
    static func shownImages(_ tools: [ToolActivity]) -> [GalleryImage] {
        tools.filter { $0.name == "show_image" }.flatMap { tool in
            let caption = Self.caption(tool.arguments)
            return (tool.attachments ?? []).filter(\.isImage).compactMap { attachment -> GalleryImage? in
                guard let id = attachment.id, !id.isEmpty else { return nil }
                return GalleryImage(id: id, filename: attachment.filename, mediaType: attachment.mediaType, caption: caption)
            }
        }
    }

    /// show_image's caption argument, when it has a non-empty one.
    static func caption(_ arguments: String?) -> String? {
        guard let data = arguments?.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let caption = (object["caption"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !caption.isEmpty else { return nil }
        return caption
    }
}
