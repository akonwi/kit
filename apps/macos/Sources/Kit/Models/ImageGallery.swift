import CoreGraphics
import Foundation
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
/// viewer asks for the file. Implementations cache within their own bounds.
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

/// The images one gallery tab steps through, and which it shows.
@MainActor @Observable
final class ImageGallery {
    let images: [GalleryImage]
    private(set) var index: Int
    /// Loads what the transcript that opened the gallery already has.
    @ObservationIgnored let loader: (any GalleryImageLoading)?

    init(images: [GalleryImage], index: Int = 0, loader: (any GalleryImageLoading)? = nil) {
        precondition(!images.isEmpty, "A gallery holds at least one image")
        self.images = images
        self.index = min(max(0, index), images.count - 1)
        self.loader = loader
    }

    var current: GalleryImage { images[index] }
    var hasPrevious: Bool { index > 0 }
    var hasNext: Bool { index < images.count - 1 }

    /// Moves by `delta` images, stopping at either end.
    func step(_ delta: Int) { index = min(max(0, index + delta), images.count - 1) }
}

/// The filmstrip's measurements. Tiles share a height and take the width
/// their image's shape gives them, within bounds.
enum FilmstripLayout {
    static let height: CGFloat = 150
    static let spacing: CGFloat = 6
    static let minimumTileWidth: CGFloat = 48
    static let maximumTileWidth: CGFloat = 400
    /// The shape a tile takes before its image's size is known.
    static let placeholderAspect: CGFloat = 16.0 / 10.0
    /// The tallest a lone image is shown.
    static let singleMaximumHeight: CGFloat = 240

    /// A tile's width for an image of `size` pixels, or the placeholder's.
    static func tileWidth(for size: CGSize?) -> CGFloat {
        let aspect = size.flatMap { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : nil } ?? placeholderAspect
        return min(max((height * aspect).rounded(), minimumTileWidth), maximumTileWidth)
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
