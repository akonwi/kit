import CoreGraphics
import Foundation
import ImageIO
import KitClient

/// A transcript's images for its galleries: sizes from the server, small
/// decodes for tiles, and files for the viewer, through the transcript's
/// attachment store. Owned by one transcript, as its store is.
@MainActor final class TranscriptImages: GalleryImageLoading {
    let store: TranscriptAttachmentStore
    /// Pixel sizes, by attachment ID, as the server reported them.
    private var sizes: [String: CGSize] = [:]
    /// File sizes, by attachment ID.
    private var byteCounts: [String: Int64] = [:]
    /// IDs the server has answered for, so a size it doesn't know isn't asked again.
    private var answered: Set<String> = []
    /// Requests under way, by the IDs they ask about, for other callers to
    /// wait on rather than ask again.
    private var pending: [String: Task<Void, Never>] = [:]
    private let thumbnails = NSCache<NSString, Thumbnail>()

    /// The decoded tiles kept for scrolling back, in bytes of pixels.
    static let thumbnailBudget = 32 * 1024 * 1024
    /// The longest side a tile decodes, about 16 MB at most, whatever size
    /// it asks for.
    static let thumbnailMaximumSide = 2048

    final class Thumbnail {
        let image: CGImage
        /// Whether this is the image's whole size, so no larger decode exists.
        let whole: Bool
        init(image: CGImage, whole: Bool) { self.image = image; self.whole = whole }
    }

    init(store: TranscriptAttachmentStore) {
        self.store = store
        thumbnails.totalCostLimit = Self.thumbnailBudget
    }

    func cachedPixelSize(_ image: GalleryImage) -> CGSize? { sizes[image.id] }

    /// The image file's size in bytes, once the server has said it.
    func cachedByteCount(_ image: GalleryImage) -> Int64? { byteCounts[image.id] }

    /// Sizes for `images`, asking the server once for those not yet known.
    /// A request that fails is asked again by the next caller; one under way
    /// is waited on. The request finishes even if its caller is cancelled.
    func pixelSizes(_ images: [GalleryImage]) async -> [String: CGSize] {
        let ids = Set(images.map(\.id))
        let missing = ids.subtracting(answered).filter { pending[$0] == nil }.sorted()
        if !missing.isEmpty {
            let request = Task { [weak self, store] in
                let resolved = try? await store.client.resolveAttachments(store.session, ids: missing)
                guard let self else { return }
                if let resolved {
                    self.answered.formUnion(missing)
                    for info in resolved.attachments ?? [] { self.remember(info) }
                }
                for id in missing { self.pending[id] = nil }
            }
            for id in missing { pending[id] = request }
        }
        for request in Set(ids.compactMap { pending[$0] }) { await request.value }
        return sizes.filter { ids.contains($0.key) }
    }

    func cachedThumbnail(_ image: GalleryImage, maxPixel: Int) -> CGImage? {
        let maxPixel = min(maxPixel, Self.thumbnailMaximumSide)
        guard let cached = thumbnails.object(forKey: image.id as NSString) else { return nil }
        return cached.whole || max(cached.image.width, cached.image.height) >= maxPixel ? cached.image : nil
    }

    func thumbnail(_ image: GalleryImage, maxPixel: Int) async throws -> CGImage {
        let maxPixel = min(maxPixel, Self.thumbnailMaximumSide)
        if let cached = cachedThumbnail(image, maxPixel: maxPixel) { return cached }
        let content = try await store.load(reference(image))
        remember(content.info)
        let data = content.data
        let preview = content.image
        // The store's preview is already decoded and small; a tile scales it
        // rather than decoding a large file a second time.
        let decoded = await Task.detached(priority: .utility) { () -> (image: CGImage, whole: Bool)? in
            if let preview, let scaled = Self.scale(preview, maxPixel: maxPixel) { return scaled }
            return Self.decode(data, maxPixel: maxPixel)
        }.value
        try Task.checkCancellation()
        guard let decoded else { throw TranscriptAttachmentStore.Failure.invalidImage }
        thumbnails.setObject(Thumbnail(image: decoded.image, whole: decoded.whole), forKey: image.id as NSString,
                             cost: decoded.image.bytesPerRow * decoded.image.height)
        return decoded.image
    }

    func data(_ image: GalleryImage) async throws -> Data {
        try await store.load(reference(image)).data
    }

    private func reference(_ image: GalleryImage) -> TranscriptAttachment {
        TranscriptAttachment(id: image.id, filename: image.filename, mediaType: image.mediaType, isImage: true)
    }

    private func remember(_ info: WireAttachmentInfo) {
        byteCounts[info.id] = info.size
        guard let width = info.width, let height = info.height, width > 0, height > 0 else { return }
        sizes[info.id] = CGSize(width: width, height: height)
    }

    /// Scales a decoded preview to at most `maxPixel` on its longer side, or
    /// nil when the preview is too small to stand in for the file.
    nonisolated static func scale(_ preview: CGImage, maxPixel: Int) -> (image: CGImage, whole: Bool)? {
        let longer = max(preview.width, preview.height)
        guard longer >= maxPixel else { return nil }
        guard longer > maxPixel else { return (preview, false) }
        let factor = CGFloat(maxPixel) / CGFloat(longer)
        let width = max(1, Int((CGFloat(preview.width) * factor).rounded()))
        let height = max(1, Int((CGFloat(preview.height) * factor).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(preview, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage().map { ($0, false) }
    }

    /// Decodes an image to at most `maxPixel` on its longer side, upright.
    nonisolated static func decode(_ data: Data, maxPixel: Int) -> (image: CGImage, whole: Bool)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel),
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return (image, max(image.width, image.height) < maxPixel)
    }
}
