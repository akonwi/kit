import AVKit
import ImageIO
import KitClient
import KitConversationUI
import SwiftUI
import UIKit

extension EnvironmentValues {
    /// The open session's attachment downloads, shared by its transcript.
    @Entry var transcriptAttachments: TranscriptAttachmentStore? = nil
    /// The open session's images for its galleries, through its downloads.
    @Entry var transcriptImages: (any GalleryImageLoading)? = nil
    /// The open session's videos for its galleries' player, when it can
    /// stage them.
    @Entry var transcriptVideos: (any GalleryVideoLoading)? = nil
}

/// A message's or tool call's attachments: its images and videos as a
/// gallery, then its other files as cards to share.
struct TranscriptAttachments: View {
    let attachments: [TranscriptAttachment]
    /// How far a filmstrip may run past the column, to the screen's edge.
    var bleed: CGFloat = 0

    var body: some View {
        let parts = TranscriptGalleries.split(attachments)
        if !attachments.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if !parts.images.isEmpty { TranscriptGallery(images: parts.images, bleed: bleed) }
                ForEach(Array(parts.others.enumerated()), id: \.offset) { _, reference in
                    AttachmentCard(reference: reference)
                }
            }
        }
    }
}

/// Images and videos shown together: one on its own with a caption, or
/// several in a filmstrip. A tap opens the viewer on that item, which
/// swipes through the rest; a video's tap is its Play.
struct TranscriptGallery: View {
    @Environment(\.transcriptImages) private var loader
    @Environment(\.transcriptVideos) private var videos
    let images: [GalleryImage]
    /// How far the filmstrip may run past the column, to the screen's edge.
    var bleed: CGFloat = 0
    @State private var viewing: Viewing?
    @Namespace private var zoom

    private struct Viewing: Identifiable { let index: Int; var id: Int { index } }

    var body: some View {
        Group {
            if images.count == 1 {
                TranscriptSingleImage(image: images[0], zoom: zoom) { viewing = Viewing(index: 0) }
            } else if images.count > 1 {
                TranscriptFilmstrip(images: images, bleed: bleed, zoom: zoom) { viewing = Viewing(index: $0) }
            }
        }
        .fullScreenCover(item: $viewing) { viewing in
            ImageViewer(gallery: ImageGallery(images: images, index: viewing.index), loader: loader, videos: videos, zoom: zoom)
        }
    }
}

/// A lone image, up to 320 pt tall and never past its pixels, with its
/// caption, or its name and size, under it.
struct TranscriptSingleImage: View {
    @Environment(\.transcriptImages) private var loader
    let image: GalleryImage
    let zoom: Namespace.ID
    let open: () -> Void
    @State private var size: CGSize?
    /// The column's width, which a wide image is fitted to.
    @State private var column: CGFloat?

    var body: some View {
        let shown = FilmstripLayout.singleSize(for: size ?? loader?.cachedPixelSize(image), width: column ?? .greatestFiniteMagnitude)
        VStack(alignment: .leading, spacing: 6) {
            // The tile waits for the column's width before it decodes.
            GalleryTile(image: image, label: TranscriptGalleries.label(image, index: 0, of: 1),
                        decodePoints: column == nil ? 0 : max(shown.width, shown.height), open: open)
                .matchedTransitionSource(id: image.id, in: zoom)
                .aspectRatio(shown.width / shown.height, contentMode: .fit)
                .frame(maxWidth: shown.width, maxHeight: shown.height)
            Text(Self.caption(image, bytes: loader?.cachedByteCount(image)))
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { column = $0 > 0 ? $0 : nil }
        .task(id: SizeRequest(id: image.id, store: loader.map { ObjectIdentifier($0) })) {
            guard let loader else { size = nil; return }
            let known = await loader.pixelSizes([image])[image.id]
            if !Task.isCancelled { size = known }
        }
    }

    private struct SizeRequest: Equatable { let id: String; let store: ObjectIdentifier? }

    /// The show_image caption, otherwise the image's name and size.
    static func caption(_ image: GalleryImage, bytes: Int64?) -> String {
        image.caption ?? ([image.filename] + [bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }]
            .compactMap { $0 }).joined(separator: " · ")
    }
}

/// Several images in one row 150 pt tall, each as wide as its shape, that
/// scrolls sideways. A tile cut by the edge says there's more.
struct TranscriptFilmstrip: View {
    @Environment(\.transcriptImages) private var loader
    let images: [GalleryImage]
    /// How far the row runs past the column on each side, to the screen's
    /// edge; its first tile still lines up with the column.
    var bleed: CGFloat = 0
    let zoom: Namespace.ID
    let open: (Int) -> Void
    @State private var sizes: [String: CGSize] = [:]

    private struct SizeRequest: Equatable { let images: [GalleryImage]; let store: ObjectIdentifier? }

    private func width(_ image: GalleryImage) -> CGFloat {
        FilmstripLayout.tileWidth(for: sizes[image.id] ?? loader?.cachedPixelSize(image))
    }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: FilmstripLayout.spacing) {
                ForEach(Array(images.enumerated()), id: \.offset) { index, image in
                    let width = width(image)
                    GalleryTile(image: image, label: TranscriptGalleries.label(image, index: index, of: images.count),
                                decodePoints: max(width, FilmstripLayout.height)) { open(index) }
                        .matchedTransitionSource(id: image.id, in: zoom)
                        .frame(width: width, height: FilmstripLayout.height)
                }
            }
        }
        .scrollIndicators(.never)
        .contentMargins(.horizontal, bleed, for: .scrollContent)
        .frame(height: FilmstripLayout.height)
        .padding(.horizontal, -bleed)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TranscriptGalleries.describe(images))
        .accessibilityIdentifier("image-filmstrip")
        .task(id: SizeRequest(images: images, store: loader.map { ObjectIdentifier($0) })) {
            guard let loader else { sizes = [:]; return }
            let known = await loader.pixelSizes(images)
            if !Task.isCancelled { sizes = known }
        }
    }
}

/// One item in a gallery. An image shows its picture, filling the frame
/// it's given, or a placeholder of that size while it loads, or the reason
/// it didn't with Retry. A video shows Play over the raised fill and its
/// name, and is never fetched for its tile. A tap opens the viewer at this
/// item, where a video starts playing.
struct GalleryTile: View {
    @Environment(\.displayScale) private var scale
    @Environment(\.transcriptImages) private var loader
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    let image: GalleryImage
    let label: String
    /// The tile's longer side in points, which sets the decode's size; 0
    /// until it is known.
    let decodePoints: CGFloat
    let open: () -> Void
    @State private var picture: CGImage?
    @State private var failure: String?
    @State private var attempt = 0
    /// The image's frames, when it's animated.
    @State private var animation: AnimatedImage?
    /// Loops an animated image while it's on screen, unless Reduce Motion is on.
    @State private var player: AnimatedImagePlayer?
    @State private var scrolledIn = true

    private var pixels: Int { FilmstripLayout.decodePixels(points: decodePoints, scale: scale) }
    private var shown: CGImage? { picture ?? loader?.cachedThumbnail(image, maxPixel: pixels) }
    /// Whether an animated tile may advance: scrolled into view in an active app.
    private var playable: Bool { scrolledIn && scenePhase == .active }

    var body: some View {
        Button {
            if image.isVideo { open() } else if failure != nil { picture = nil; attempt += 1 } else if shown != nil { open() }
        } label: {
            content
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(image.caption ?? "")
        .accessibilityHint(hint)
        .accessibilityIdentifier(image.isVideo ? "attachment-video" : "attachment-image")
        .task(id: Request(id: image.id, pixels: pixels, attempt: attempt, store: loader.map { ObjectIdentifier($0) })) {
            failure = nil
            // A video's tile is drawn without its file.
            guard !image.isVideo, decodePoints > 0 else { return }
            guard let loader else { failure = "Image unavailable"; return }
            do {
                if let cached = loader.cachedThumbnail(image, maxPixel: pixels) {
                    picture = cached
                } else {
                    let decoded = try await loader.thumbnail(image, maxPixel: pixels)
                    guard !Task.isCancelled else { return }
                    picture = decoded
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
                return
            }
            // The still shows first; an animated one starts once its file is read.
            let animation = try? await loader.animation(image)
            guard !Task.isCancelled else { return }
            self.animation = animation
            makePlayer()
        }
        .onScrollVisibilityChange(threshold: 0.01) { scrolledIn = $0 }
        .onChange(of: playable) { player?.isActive = playable }
        .onChange(of: reduceMotion) { makePlayer() }
        // Off screen, the picture is left to the loader's bounded cache.
        .onDisappear {
            picture = nil
            player?.isActive = false
            player = nil
            animation = nil
        }
    }

    /// Loops the animated image from its first frame, held still under
    /// Reduce Motion, where the viewer plays it on request.
    private func makePlayer() {
        player?.isActive = false
        guard let animation, !reduceMotion else { player = nil; return }
        let player = AnimatedImagePlayer(image: animation, maxPixel: pixels, playing: true, first: shown)
        player.isActive = playable
        self.player = player
    }

    private struct Request: Equatable { let id: String; let pixels: Int; let attempt: Int; let store: ObjectIdentifier? }

    private var hint: String {
        if image.isVideo { return "Plays the video full screen" }
        return failure != nil ? "Tries loading the image again" : "Opens the image full screen"
    }

    /// The raised fill sizes the tile to its frame; the picture fills it
    /// and is cut to it.
    private var content: some View {
        Theme.raised
            .overlay {
                if image.isVideo {
                    VStack(spacing: 8) {
                        Image(systemName: "play.fill").font(.system(size: 20)).foregroundStyle(Theme.accent)
                        Text(image.filename).font(.system(size: 12)).foregroundStyle(Theme.muted)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .padding(.horizontal, 8)
                    .accessibilityHidden(true)
                } else if let shown {
                    Image(decorative: player?.frame ?? shown, scale: 1).resizable().aspectRatio(contentMode: .fill)
                } else if let failure {
                    VStack(spacing: 6) {
                        Image(systemName: "photo").foregroundStyle(Theme.muted)
                        Text(failure).font(.system(size: 12)).foregroundStyle(Theme.muted)
                            .multilineTextAlignment(.center).lineLimit(2)
                        if loader != nil { Text("Retry").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent) }
                    }
                    .padding(8)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let animation, shown != nil { AnimatedImageBadge(animation.format, size: 11) }
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius))
            .overlay { RoundedRectangle(cornerRadius: Theme.controlRadius).strokeBorder(Theme.border, lineWidth: 0.5) }
            .contentShape(Rectangle())
    }
}

/// One file attachment, downloaded when it appears, as a card to share.
private struct AttachmentCard: View {
    @Environment(\.transcriptAttachments) private var store
    let reference: TranscriptAttachment
    @State private var content: TranscriptAttachmentStore.Content?
    /// The downloaded bytes as a file, to share.
    @State private var file: URL?
    @State private var error: String?
    @State private var attempt = 0

    private var filename: String { content?.info.filename ?? reference.filename }
    private var isImage: Bool { reference.isImage || reference.mediaType?.hasPrefix("image/") == true }

    var body: some View {
        card
            .frame(maxWidth: .infinity, alignment: .leading)
            .task(id: Request(reference: reference, session: store?.session, attempt: attempt)) {
                content = nil; file = nil; error = nil
                guard let store else { error = "Attachment unavailable"; return }
                do {
                    let loaded = try await store.load(reference)
                    // A row given another attachment cancels this load; its results are dropped.
                    guard !Task.isCancelled else { return }
                    content = loaded
                    let written = await GalleryFiles.write(loaded.data, id: loaded.info.id, filename: loaded.info.filename)
                    if !Task.isCancelled { file = written }
                } catch is CancellationError {
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
            }
    }

    /// A file's name, size, and preview, or the download's progress or failure.
    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: isImage ? "photo" : "doc")
                    .foregroundStyle(Theme.muted)
                Text(filename)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if let content {
                    Text(ByteCountFormatter.string(fromByteCount: content.info.size, countStyle: .file))
                        .foregroundStyle(Theme.muted)
                }
                if let file {
                    ShareLink(item: file) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Share \(filename)")
                }
            }
            .font(.system(size: 13))
            if let text = content?.text {
                Text(text.split(separator: "\n", omittingEmptySubsequences: false).prefix(8).joined(separator: "\n"))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.text)
                    .lineLimit(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error {
                HStack(spacing: 8) {
                    Text(error).foregroundStyle(Theme.muted)
                    if store != nil, reference.id != nil {
                        Button("Retry") { attempt += 1 }.foregroundStyle(Theme.accent)
                    }
                }
                .font(.system(size: 13))
            } else if content == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(isImage ? "Loading image…" : "Loading attachment…").foregroundStyle(Theme.muted)
                }
                .font(.system(size: 13))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.controlRadius))
        .overlay { RoundedRectangle(cornerRadius: Theme.controlRadius).strokeBorder(Theme.border, lineWidth: 0.5) }
    }

    private struct Request: Equatable {
        let reference: TranscriptAttachment
        let session: String?
        let attempt: Int
    }
}

/// Temporary copies of attachments, to share.
enum GalleryFiles {
    /// Writes an attachment to a temporary file named as it was attached,
    /// in a folder of its own so two files with one name don't collide.
    static func write(_ data: Data, id: String, filename: String) async -> URL? {
        await Task.detached(priority: .utility) {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("attachments", isDirectory: true)
                .appendingPathComponent(id, isDirectory: true)
            let name = URL(fileURLWithPath: filename).lastPathComponent
            let url = folder.appendingPathComponent(name.isEmpty ? id : name)
            // A copy already written is reused only if it holds these bytes' count.
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size == data.count {
                return url
            }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                return url
            } catch {
                return nil
            }
        }.value
    }
}

/// A gallery full screen: swipe sideways through its images, pinch or
/// double-tap to zoom one, and share the one shown. It zooms from and back
/// to the tile, and a swipe down closes it.
struct ImageViewer: View {
    @State private var gallery: ImageGallery
    let loader: (any GalleryImageLoading)?
    let zoom: Namespace.ID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position: Int?
    @State private var pages: ViewerPages

    init(gallery: ImageGallery, loader: (any GalleryImageLoading)?, videos: (any GalleryVideoLoading)? = nil,
         zoom: Namespace.ID) {
        _gallery = State(initialValue: gallery)
        _pages = State(initialValue: ViewerPages(images: gallery.images, loader: loader, videos: videos,
                                                 takePlayRequest: { [gallery] in gallery.takePlayRequest($0) }))
        self.loader = loader
        self.zoom = zoom
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                pager
                ViewerFooter(gallery: gallery, loader: loader) { position = $0 }
            }
            .background(.black)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) { title }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", role: .confirm) { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    ViewerShareButton(gallery: gallery, pages: pages)
                }
                ToolbarItem(placement: .topBarLeading) {
                    ViewerPlaybackButton(picture: pages.picture(gallery.current))
                }
            }
        }
        .navigationTransition(.zoom(sourceID: gallery.current.id, in: zoom))
        .interactiveDismissDisabled(pages.zoomed)
        .accessibilityIdentifier("image-viewer")
        .onAppear {
            pages.reducesMotion = reduceMotion
            position = gallery.index
            pages.keep(around: gallery.index)
        }
        .onChange(of: reduceMotion) { _, reduce in
            pages.reducesMotion = reduce
            if reduce { pages.pauseAnimations() }
        }
        .onDisappear { pages.stop() }
        .onChange(of: position) { _, index in
            // A swipe moves on once it comes to rest, so the title and the
            // strip don't change under it; a jump moves on at once.
            if !pages.paging, let index { show(index) }
        }
    }

    private func show(_ index: Int) {
        gallery.select(index)
        pages.zoomed = false
        pages.keep(around: gallery.index)
    }

    /// "2 of 4" over the file name, or the name alone for one image.
    private var title: some View {
        VStack(spacing: 1) {
            if gallery.images.count > 1 {
                Text("\(gallery.index + 1) of \(gallery.images.count)")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(gallery.current.filename)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1).truncationMode(.middle)
            } else {
                Text(gallery.current.filename)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// One page per image; paging stops while the shown one is zoomed in.
    private var pager: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(Array(gallery.images.enumerated()), id: \.offset) { index, image in
                    // Equatable, so moving to another image redraws only
                    // the page that was shown and the one now shown.
                    ViewerPage(image: image, picture: pages.picture(image), shown: index == gallery.index, pages: pages,
                               place: gallery.images.count > 1 ? "\(index + 1) of \(gallery.images.count)" : nil,
                               adjust: gallery.images.count > 1 ? { step($0) } as (AccessibilityAdjustmentDirection) -> Void : nil)
                        .equatable()
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $position)
        .onScrollPhaseChange { _, phase in
            pages.paging = phase != .idle
            if phase == .idle, let position, position != gallery.index { show(position) }
        }
        .scrollDisabled(pages.zoomed || gallery.images.count < 2)
        .scrollIndicators(.never)
    }

    /// VoiceOver's swipe up or down on the shown image moves to the next or previous one.
    private func step(_ direction: AccessibilityAdjustmentDirection) {
        switch direction {
        case .increment: position = min(gallery.images.count - 1, gallery.index + 1)
        case .decrement: position = max(0, gallery.index - 1)
        @unknown default: break
        }
    }
}

/// What the viewer's pages share, kept apart from the viewer so that a
/// change to it redraws only what reads it: the zoom, the files to share,
/// and the decoded pictures. It keeps the shown image and those either side
/// of it decoded, so a swipe lands on a picture already made, and releases
/// the rest.
@MainActor @Observable
final class ViewerPages {
    /// Whether the shown image is zoomed in.
    var zoomed = false
    /// The images' files, to share, by image ID, once written.
    var files: [String: URL] = [:]
    /// Whether a swipe is under way, which defers moving on until it ends.
    @ObservationIgnored var paging = false
    /// Whether Reduce Motion is on, so animated images open paused.
    @ObservationIgnored var reducesMotion = false
    @ObservationIgnored let images: [GalleryImage]
    @ObservationIgnored let loader: (any GalleryImageLoading)?
    /// Stages the gallery's videos for the player, which a video's page
    /// does while it's shown.
    @ObservationIgnored let videos: (any GalleryVideoLoading)?
    /// Whether Play asked for a video, answering once.
    @ObservationIgnored let takePlayRequest: (String) -> Bool
    /// One per image, made up front so each page watches only its own.
    @ObservationIgnored private let pictures: [String: ViewerPicture]
    @ObservationIgnored private var loads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let decoder: ViewerDecoder

    /// How many images either side of the shown one are kept decoded.
    nonisolated static let neighbours = 1

    init(images: [GalleryImage], loader: (any GalleryImageLoading)?, videos: (any GalleryVideoLoading)? = nil,
         takePlayRequest: @escaping (String) -> Bool = { _ in false },
         decode: @escaping @Sendable (Data) -> UIImage? = ViewerPage.decode) {
        self.images = images
        self.loader = loader
        self.videos = videos
        self.takePlayRequest = takePlayRequest
        decoder = ViewerDecoder(decode: decode)
        pictures = Dictionary(images.map { ($0.id, ViewerPicture()) }, uniquingKeysWith: { first, _ in first })
    }

    func picture(_ image: GalleryImage) -> ViewerPicture { pictures[image.id] ?? ViewerPicture() }

    /// The IDs decoded with the image at `index` shown.
    func kept(around index: Int) -> Set<String> {
        let range = max(0, index - Self.neighbours)...min(images.count - 1, index + Self.neighbours)
        return images.isEmpty ? [] : Set(images[range].map(\.id))
    }

    /// Decodes the image at `index` and its neighbours, shown first, and
    /// releases the others.
    func keep(around index: Int) {
        let kept = kept(around: index)
        for (id, picture) in pictures where !kept.contains(id) {
            loads.removeValue(forKey: id)?.cancel()
            picture.release()
        }
        guard images.indices.contains(index) else { return }
        let order = [index] + (1...max(1, Self.neighbours)).flatMap { [index + $0, index - $0] }
        for image in order.filter(images.indices.contains).map({ images[$0] }) { load(image) }
    }

    /// Pauses every animated image, as turning Reduce Motion on does.
    func pauseAnimations() {
        for picture in pictures.values { picture.player?.pause() }
    }

    /// Stops decoding and lets every picture go, for a viewer that closed.
    func stop() {
        for load in loads.values { load.cancel() }
        loads.removeAll()
        for picture in pictures.values { picture.release() }
    }

    /// Tries a failed image again.
    func retry(_ image: GalleryImage) {
        pictures[image.id]?.failure = nil
        load(image)
    }

    private func load(_ image: GalleryImage) {
        // A video's page stages it for its player while it's shown.
        guard !image.isVideo else { return }
        guard let picture = pictures[image.id], picture.image == nil, picture.failure == nil, loads[image.id] == nil else { return }
        guard let loader else { picture.failure = "Image unavailable"; return }
        let decoder = decoder
        loads[image.id] = Task { [weak self] in
            defer { if !Task.isCancelled { self?.loads[image.id] = nil } }
            do {
                let data = try await loader.data(image)
                try Task.checkCancellation()
                let decoded = await decoder.picture(data)
                try Task.checkCancellation()
                guard let decoded else { picture.failure = "This image can’t be shown."; return }
                let animation = await AnimatedImage.read(data)
                try Task.checkCancellation()
                picture.image = decoded
                if let animation {
                    picture.player = AnimatedImagePlayer(image: animation, maxPixel: animation.frameSide(within: ViewerPage.animatedSide),
                                                         playing: self?.reducesMotion != true, first: decoded.cgImage)
                }
                if let url = await GalleryFiles.write(data, id: image.id, filename: image.filename), !Task.isCancelled {
                    self?.files[image.id] = url
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { picture.failure = error.localizedDescription }
            }
        }
    }
}

/// Decodes the viewer's pictures off the main thread one at a time, and
/// skips any no longer wanted when its turn comes, so swiping quickly past
/// many large images never has more than one decode under way.
actor ViewerDecoder {
    private let decode: @Sendable (Data) -> UIImage?

    init(decode: @escaping @Sendable (Data) -> UIImage?) { self.decode = decode }

    func picture(_ data: Data) -> UIImage? {
        Task.isCancelled ? nil : decode(data)
    }
}

/// Lets the shown page's animated image advance while the app is active.
private struct ViewerPlaybackClock: View {
    @Environment(\.scenePhase) private var scenePhase
    let player: AnimatedImagePlayer
    let shown: Bool

    var body: some View {
        Color.clear
            .onChange(of: shown && scenePhase == .active, initial: true) { _, active in player.isActive = active }
            .onDisappear { player.isActive = false }
    }
}

/// Pause or Play for the shown image, when it's animated.
struct ViewerPlaybackButton: View {
    let picture: ViewerPicture

    var body: some View {
        if let player = picture.player {
            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("image-playback")
        }
    }
}

/// One image's decoded picture in the viewer, or why it couldn't be shown.
@MainActor @Observable
final class ViewerPicture {
    fileprivate(set) var image: UIImage?
    /// Plays an animated image; nil for a still one.
    fileprivate(set) var player: AnimatedImagePlayer?
    var failure: String?

    /// Lets the picture go; one that failed is tried again when kept next.
    func release() {
        player?.isActive = false
        player = nil
        image = nil
        failure = nil
    }
}

/// Shares the shown image's file, once written.
private struct ViewerShareButton: View {
    let gallery: ImageGallery
    let pages: ViewerPages

    var body: some View {
        if let file = pages.files[gallery.current.id] {
            ShareLink(item: file) { Image(systemName: "square.and.arrow.up") }
                .accessibilityLabel("Share image")
        }
    }
}

/// One image in the viewer, at most 4096 pixels on its longer side once
/// decoded; until then its thumbnail, if one is ready.
struct ViewerPage: View, Equatable {
    let image: GalleryImage
    let picture: ViewerPicture
    /// Whether it's the image the viewer shows, whose zoom the viewer follows.
    let shown: Bool
    let pages: ViewerPages
    /// "2 of 4" in a gallery, read by VoiceOver after the image's name.
    var place: String? = nil
    /// Moves through the gallery when VoiceOver adjusts the image. It reads
    /// the gallery when called, so pages are equal whatever it captured.
    var adjust: ((AccessibilityAdjustmentDirection) -> Void)? = nil

    /// The longest side the viewer decodes: sharp when zoomed on a phone,
    /// and about 64 MB at most however large the file.
    nonisolated static let maximumSide = 4096
    /// The longest side an animated image's frames are decoded at, so the
    /// two a player holds stay under about 32 MB.
    nonisolated static let animatedSide = 2048

    nonisolated static func == (lhs: ViewerPage, rhs: ViewerPage) -> Bool {
        lhs.image == rhs.image && lhs.picture === rhs.picture && lhs.shown == rhs.shown && lhs.pages === rhs.pages
            && lhs.place == rhs.place && (lhs.adjust == nil) == (rhs.adjust == nil)
    }

    /// The viewer's zoom for the shown image; any other stays fitted.
    private var zoomed: Binding<Bool> {
        guard shown else { return .constant(false) }
        let pages = pages
        return Binding { pages.zoomed } set: { pages.zoomed = $0 }
    }

    var body: some View {
        Group {
            if image.isVideo {
                // The player's own controls stay VoiceOver's; the strip
                // under it moves through the gallery.
                GalleryVideoPage(video: image, loader: pages.videos, shown: shown,
                                 takePlayRequest: { [pages] in pages.takePlayRequest($0) })
            } else if let decoded = picture.image {
                let fitted = ZoomableImage(image: picture.player?.frame.map { Image(decorative: $0, scale: 1) } ?? Image(uiImage: decoded),
                                           zoomed: zoomed)
                    .background { if let player = picture.player { ViewerPlaybackClock(player: player, shown: shown) } }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(image.caption.map { "\(image.filename), \($0)" } ?? image.filename)
                    .accessibilityValue(place ?? "")
                    .accessibilityAddTraits(.isImage)
                if let adjust { fitted.accessibilityAdjustableAction(adjust) } else { fitted }
            } else if let failure = picture.failure {
                VStack(spacing: 10) {
                    Text(failure).foregroundStyle(.white.opacity(0.7))
                    Button("Retry") { pages.retry(image) }
                }
            } else if let preview = pages.loader?.cachedThumbnail(image, maxPixel: 1) {
                Image(decorative: preview, scale: 1).resizable().scaledToFit()
                    .overlay { ProgressView().tint(.white) }
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Decodes upright, downsampled to at most `maximumSide`.
    nonisolated static func decode(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: maximumSide,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// A video's page in the viewer: staged through the viewer's video loader
/// while it's shown, then played in the native player, which starts only
/// when Play asked for it. Swiping away or closing the viewer pauses it and
/// lets its copy go.
struct GalleryVideoPage: View {
    @Environment(\.scenePhase) private var scenePhase
    let video: GalleryImage
    let loader: (any GalleryVideoLoading)?
    let shown: Bool
    let takePlayRequest: (String) -> Bool
    @State private var playback = GalleryVideoPlayback()
    @State private var attempt = 0

    private struct Request: Equatable { let attempt: Int; let loader: ObjectIdentifier? }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: shown ? Request(attempt: attempt, loader: loader.map { ObjectIdentifier($0) }) : nil) {
                guard shown else { playback.release(); return }
                await playback.load(video, from: loader, play: takePlayRequest(video.id))
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { playback.pause() } }
            .onDisappear { playback.release() }
    }

    @ViewBuilder private var content: some View {
        switch playback.phase {
        case .ready:
            if let player = playback.player { VideoPlayer(player: player).accessibilityIdentifier("gallery-video") }
        case .failed(let message):
            VStack(spacing: 10) {
                Text(message).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
                if loader != nil { Button("Retry") { attempt += 1 } }
            }
            .padding(20)
        case .preparing(let written, let total):
            VStack(spacing: 10) {
                ProgressView().tint(.white)
                Text(Self.progress(written: written, total: total)).foregroundStyle(.white.opacity(0.7))
            }
            .font(.system(size: 15))
        case .idle:
            Image(systemName: "play.fill").font(.system(size: 28)).foregroundStyle(.white.opacity(0.5))
        }
    }

    /// "Preparing video… 8 MB of 18 MB", as far as it's known.
    static func progress(written: Int64, total: Int64?) -> String {
        guard written > 0 else { return "Preparing video…" }
        let done = ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
        guard let total, total > 0 else { return "Preparing video… \(done)" }
        return "Preparing video… \(done) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
    }
}

/// Under the viewer's image: its caption, and for a gallery a strip of
/// thumbnails as wide as their shapes, the shown one ringed, to jump to.
struct ViewerFooter: View {
    let gallery: ImageGallery
    let loader: (any GalleryImageLoading)?
    let select: (Int) -> Void

    var body: some View {
        VStack(spacing: 14) {
            if let caption = gallery.current.caption {
                Text(caption)
                    .font(.system(size: 15))
                    .foregroundStyle(Color(white: 0.78))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 20)
            }
            if gallery.images.count > 1 {
                ScrollViewReader { reader in
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 6) {
                            ForEach(Array(gallery.images.enumerated()), id: \.offset) { index, image in
                                ViewerThumbnail(image: image, loader: loader, selected: index == gallery.index)
                                    .onTapGesture { select(index) }
                                    .accessibilityLabel(TranscriptGalleries.label(image, index: index, of: gallery.images.count))
                                    .accessibilityAddTraits(index == gallery.index ? [.isButton, .isSelected] : .isButton)
                                    .id(index)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 3)
                    }
                    .scrollIndicators(.never)
                    // A few thumbnails sit centred under the image.
                    .defaultScrollAnchor(.center, for: .alignment)
                    .onChange(of: gallery.index, initial: true) { _, index in
                        withAnimation(.snappy) { reader.scrollTo(index, anchor: .center) }
                    }
                }
                .frame(height: FilmstripLayout.thumbnailHeight + 6)
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 8)
    }
}

/// One thumbnail in the viewer's strip.
private struct ViewerThumbnail: View {
    @Environment(\.displayScale) private var scale
    let image: GalleryImage
    let loader: (any GalleryImageLoading)?
    let selected: Bool
    @State private var picture: CGImage?

    private var width: CGFloat { FilmstripLayout.thumbnailWidth(for: loader?.cachedPixelSize(image)) }
    private var pixels: Int { FilmstripLayout.decodePixels(points: max(width, FilmstripLayout.thumbnailHeight), scale: scale) }

    var body: some View {
        Color(white: 0.2)
            .overlay {
                if image.isVideo {
                    Image(systemName: "play.fill").font(.system(size: 13)).foregroundStyle(.white)
                } else if let picture = picture ?? loader?.cachedThumbnail(image, maxPixel: pixels) {
                    Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .frame(width: width, height: FilmstripLayout.thumbnailHeight)
            .clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius))
            .opacity(selected ? 1 : 0.7)
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: Theme.controlRadius + 2).strokeBorder(.white, lineWidth: 2).padding(-3)
                }
            }
            .contentShape(Rectangle())
            .task(id: image.id) {
                guard !image.isVideo, picture == nil, let loader else { return }
                let decoded = try? await loader.thumbnail(image, maxPixel: pixels)
                if !Task.isCancelled { picture = decoded }
            }
            .onDisappear { picture = nil }
    }
}

/// An image fitted to its space: pinch or double-tap to zoom, drag to pan.
/// Dragging pans only while zoomed in, so at its fitted size a drag reaches
/// what's beneath it, such as the viewer's paging.
struct ZoomableImage: View {
    let image: Image
    /// Whether it's zoomed in, for a viewer that pages between images.
    var zoomed: Binding<Bool>? = nil
    @State private var scale: CGFloat = 1
    @State private var settledScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var settledOffset: CGSize = .zero

    var body: some View {
        image.resizable().scaledToFit()
            .scaleEffect(scale)
            .offset(offset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(zoom)
            // Alongside the pinch, not after it: a gesture added after
            // another on the same view waits for it to fail, and a pinch
            // doesn't fail until the finger lifts, so the drag arrived all
            // at once at the end.
            .simultaneousGesture(pan, including: scale > 1 ? .all : .subviews)
            .onTapGesture(count: 2) {
                withAnimation(.snappy) {
                    scale = scale > 1 ? 1 : 2.5
                    settledScale = scale
                    offset = .zero
                    settledOffset = .zero
                }
            }
            .onChange(of: scale > 1) { _, isZoomed in zoomed?.wrappedValue = isZoomed }
            .onChange(of: zoomed?.wrappedValue) { _, isZoomed in
                // The viewer moved on: show this one fitted again.
                if isZoomed == false, scale > 1 {
                    scale = 1; settledScale = 1; offset = .zero; settledOffset = .zero
                }
            }
    }

    private var zoom: some Gesture {
        MagnifyGesture()
            .onChanged { scale = min(max(settledScale * $0.magnification, 1), 8) }
            .onEnded { _ in
                settledScale = scale
                if scale == 1 { withAnimation(.snappy) { offset = .zero; settledOffset = .zero } }
            }
    }

    private var pan: some Gesture {
        DragGesture()
            .onChanged { value in
                guard scale > 1 else { return }
                offset = CGSize(width: settledOffset.width + value.translation.width,
                                height: settledOffset.height + value.translation.height)
            }
            .onEnded { _ in settledOffset = offset }
    }
}
