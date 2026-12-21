import AppKit
import AVKit
import Carbon.HIToolbox
import ImageIO
import KitClient
import KitConversationUI
import SwiftUI

/// A transcript image at full size, loaded from its attachment and shown in
/// an `ImageViewer`, or a transcript video in its player. A tab opened from
/// a gallery steps through its items; a restored tab shows the one item its
/// identity names, a video by its name's extension.
struct ImagePane: View {
    let state: SessionStore
    let id: String
    let filename: String
    /// Decoded images by attachment ID: the one shown and those beside it.
    @State private var loaded: [String: LoadedImage] = [:]
    @State private var error: String?
    @State private var attempt = 0
    @State private var restoredVideos: TranscriptVideos?

    private var pane: WorkspacePane { .image(id: id, filename: filename) }
    private var gallery: ImageGallery? { state.ui.workspace.imageGallery(pane) }
    private var shown: GalleryImage {
        gallery?.current ?? GalleryImage(id: id, filename: filename, kind: GalleryMediaKind(restoredFilename: filename))
    }

    var body: some View {
        ImageViewer(workspace: state.ui.workspace, pane: pane, image: loaded[shown.id], title: shown.filename,
                    gallery: gallery, caption: shown.caption, failure: error, retry: { attempt += 1 },
                    video: shown.isVideo ? shown : nil, videoLoader: gallery?.videos ?? restoredVideos)
            .task(id: Request(server: state.serverID, session: state.selectedID, image: shown.id,
                              gallery: gallery.map { ObjectIdentifier($0) }, attempt: attempt)) {
                if shown.isVideo, gallery?.videos == nil, let client = state.attachmentClient {
                    restoredVideos = TranscriptVideos(store: TranscriptAttachmentStore(client: client, session: state.selectedID))
                } else { restoredVideos = nil }
                await load(shown)
            }
    }

    private struct Request: Equatable {
        let server: String; let session: String; let image: String; let gallery: ObjectIdentifier?; let attempt: Int
    }

    private func load(_ image: GalleryImage) async {
        error = nil
        // A video is staged by its player, not fetched as an image.
        guard !image.isVideo else { return }
        let order = gallery?.images ?? [image]
        if loaded[image.id] != nil { loaded = Self.keeping(loaded, near: image.id, in: order); return }
        do {
            let data: Data
            if let loader = gallery?.loader {
                data = try await loader.data(image)
            } else {
                guard let client = state.attachmentClient else { error = "Image unavailable"; return }
                let resolved = try await client.resolveAttachments(state.selectedID, ids: [image.id])
                try Task.checkCancellation()
                guard let info = resolved.attachments?.first(where: { $0.id == image.id }) else { error = "Image unavailable"; return }
                data = try await client.attachmentContent(state.selectedID, info: info)
            }
            try Task.checkCancellation()
            let decoded = await Task.detached(priority: .userInitiated, operation: { LoadedImage(data: data) }).value
            try Task.checkCancellation()
            guard let decoded else { error = "This image can’t be shown."; return }
            loaded = Self.keeping(loaded.merging([image.id: decoded]) { $1 }, near: image.id, in: order)
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    /// The bytes of decoded neighbours a tab keeps beside the image it shows.
    static let neighbourBudget = 128 * 1024 * 1024

    /// Keeps the decoded image for `id`, and its neighbours while they fit
    /// the budget together, so stepping back is instant without the tab
    /// holding every image of a gallery.
    static func keeping(_ images: [String: LoadedImage], near id: String, in order: [GalleryImage],
                        budget: Int = neighbourBudget) -> [String: LoadedImage] {
        guard let index = order.firstIndex(where: { $0.id == id }) else { return images.filter { $0.key == id } }
        var kept = images.filter { $0.key == id }
        var spent = 0
        for neighbour in [index - 1, index + 1] where order.indices.contains(neighbour) {
            guard let image = images[order[neighbour].id] else { continue }
            guard spent + image.cost <= budget else { continue }
            spent += image.cost
            kept[order[neighbour].id] = image
        }
        return kept
    }
}

/// A decoded image fitted to its pane, zoomable, and pannable, with its
/// size, Copy, and Save As in the header. `leading` labels where the image
/// came from, such as a file's machine. With a gallery, ‹ › and ← → step
/// through its items and a strip of them runs along the bottom. A gallery's
/// video plays in the native player in the image's place, without zoom.
struct ImageViewer<Leading: View>: View {
    @Environment(\.mica) private var theme
    let workspace: WorkspaceState
    let pane: WorkspacePane
    /// The image, or nil while it loads or when it failed.
    let image: LoadedImage?
    let title: String
    /// Said after the image's size, such as that it changed while it loaded.
    var note: String?
    var gallery: ImageGallery?
    /// Shown under the image, such as a show_image caption.
    var caption: String?
    /// Why the image isn't shown, with Retry.
    var failure: String?
    var retry: (() -> Void)?
    /// The gallery's video shown in the image's place.
    var video: GalleryImage?
    var videoLoader: (any GalleryVideoLoading)?
    @ViewBuilder var leading: () -> Leading
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var zoom = ImageZoom()
    @State private var error: String?
    /// Plays an animated image; nil for a still one.
    @State private var player: AnimatedImagePlayer?
    @State private var onScreen = true

    init(workspace: WorkspaceState, pane: WorkspacePane, image: LoadedImage?, title: String, note: String? = nil,
         gallery: ImageGallery? = nil, caption: String? = nil, failure: String? = nil, retry: (() -> Void)? = nil,
         video: GalleryImage? = nil, videoLoader: (any GalleryVideoLoading)? = nil, @ViewBuilder leading: @escaping () -> Leading = { EmptyView() }) {
        self.workspace = workspace; self.pane = pane; self.image = image; self.title = title; self.note = note
        self.gallery = gallery; self.caption = caption; self.failure = failure; self.retry = retry
        self.video = video; self.videoLoader = videoLoader; self.leading = leading
    }

    /// Zoom and step shortcuts apply only to the image in the focused tile.
    private var focused: Bool { workspace.selected == pane && workspace.isVisible(pane) }
    private var stepping: ImageGallery? { gallery.flatMap { $0.images.count > 1 ? $0 : nil } }
    /// Whether an animated image may advance: its tab shows and its window can be seen.
    private var playable: Bool { video == nil && onScreen && workspace.isVisible(pane) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rule()
            if let error {
                Text(error).font(.kit(size: 11)).foregroundStyle(theme.muted).padding(12)
                Rule()
            }
            stage
            if let caption, !caption.isEmpty {
                Text(caption).font(.kit(size: 12)).foregroundStyle(theme.muted)
                    .multilineTextAlignment(.center).lineLimit(3)
                    .frame(maxWidth: .infinity).padding(.horizontal, 20).padding(.vertical, 10)
                    .textSelection(.enabled)
            }
            if let stepping {
                Rule()
                ImageGalleryStrip(gallery: stepping)
            }
        }
        .background {
            if focused {
                if video == nil { ZoomShortcuts(zoom: zoom) }
                if let stepping { StepShortcuts(gallery: stepping) }
                if let player { PlaybackShortcut(player: player) }
            }
        }
        .background { OnScreenReader { onScreen = $0 } }
        // Each image starts fitted.
        .onChange(of: gallery?.index) { zoom.fit() }
        .onChange(of: image?.animation.map(ObjectIdentifier.init), initial: true) { makePlayer() }
        .onChange(of: playable) { player?.isActive = playable }
        .onChange(of: reduceMotion) { if reduceMotion { player?.pause() } }
        .onDisappear { player?.isActive = false }
    }

    /// A player for an animated image, starting on the frame already
    /// decoded; it plays at once unless Reduce Motion is on.
    private func makePlayer() {
        player?.isActive = false
        guard let image, let animation = image.animation else { player = nil; return }
        let side = max(image.cgImage.width, image.cgImage.height)
        let player = AnimatedImagePlayer(image: animation, maxPixel: animation.frameSide(within: side),
                                         playing: !reduceMotion, first: image.cgImage)
        player.isActive = playable
        self.player = player
    }

    @ViewBuilder private var stage: some View {
        if let video {
            // Keyed by the video, so leaving it lets its player go.
            GalleryVideoStage(video: video, loader: videoLoader ?? gallery?.videos, visible: workspace.isVisible(pane),
                              playRevision: gallery?.playRevision ?? 0,
                              takePlayRequest: { gallery?.takePlayRequest(video.id) ?? false })
                .id(video.id)
        } else if let image {
            ImageCanvas(image: player?.frame ?? image.cgImage, size: CGSize(width: image.cgImage.width, height: image.cgImage.height),
                        zoom: zoom, checker: (theme.raised, theme.surface))
                .accessibilityLabel("Image: " + title)
        } else if let failure {
            VStack(spacing: 10) {
                Text(failure).foregroundStyle(theme.muted)
                if let retry { Button("Retry", action: retry).buttonStyle(FormButtonStyle()) }
            }
            .font(.kit(size: 12))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            KitSpinner("Loading image…").font(.kit(size: 12)).foregroundStyle(theme.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            leading()
            if let stepping {
                HStack(spacing: 2) {
                    StepButton(icon: .caretLeft, label: "Previous image", enabled: stepping.hasPrevious) { stepping.step(-1) }
                    StepButton(icon: .caretRight, label: "Next image", enabled: stepping.hasNext) { stepping.step(1) }
                }
            }
            Text(title).font(.kit(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            Text(details).font(.kit(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
            Spacer(minLength: 8)
            if video == nil, let image {
                if let player { PlaybackButton(player: player) }
                ZoomControls(zoom: zoom)
                Button { copy(image) } label: { IconView(.copy, size: 12) }
                    .buttonStyle(.plain).foregroundStyle(theme.muted)
                    .help("Copy image").accessibilityLabel("Copy image")
                Button("Save As…") { save(image) }.buttonStyle(.plain).font(.kit(size: 11))
            }
        }
        .foregroundStyle(theme.text)
        .padding(.horizontal, 20).frame(height: 38)
    }

    /// “2 of 4”, the pixel and file size, and the note, as far as they're known.
    private var details: String {
        var parts: [String] = []
        if let stepping { parts.append("\(stepping.index + 1) of \(stepping.images.count)") }
        if let video {
            if let bytes = gallery?.loader?.cachedByteCount(video) {
                parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
            }
        } else if let image {
            parts.append("\(image.width) × \(image.height)")
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(image.data.count), countStyle: .file))
        }
        if let note { parts.append(note) }
        return parts.joined(separator: " · ")
    }

    private func copy(_ image: LoadedImage) {
        ImagePasteboard.write(NSImage(cgImage: image.cgImage, size: .zero), file: image.data, animation: image.animation)
    }

    private func save(_ image: LoadedImage) {
        let data = image.data
        let panel = NSSavePanel()
        panel.nameFieldStringValue = URL(fileURLWithPath: title).lastPathComponent
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try data.write(to: url, options: .atomic) }
            catch { self.error = "Couldn’t save the image: " + error.localizedDescription }
        }
    }
}

/// A gallery's video in its tab: staged through the gallery's video loader
/// while its tab is visible, then shown in the native player, which starts
/// only when Play asked for it. Hiding the tab or leaving the video pauses
/// it and lets its copy go.
struct GalleryVideoStage: View {
    @Environment(\.mica) private var theme
    let video: GalleryImage
    let loader: (any GalleryVideoLoading)?
    let visible: Bool
    var playRevision = 0
    let takePlayRequest: () -> Bool
    @State private var playback = GalleryVideoPlayback()
    @State private var attempt = 0

    private struct Request: Equatable { let attempt: Int; let loader: ObjectIdentifier? }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: visible ? Request(attempt: attempt, loader: loader.map { ObjectIdentifier($0) }) : nil) {
                guard visible else { playback.release(); return }
                await playback.load(video, from: loader, play: takePlayRequest())
                playIfReady()
            }
            .onChange(of: playRevision) { playIfReady() }
            .onDisappear { playback.release() }
    }

    private func playIfReady() {
        if visible, let player = playback.player, takePlayRequest() { player.play() }
    }

    @ViewBuilder private var content: some View {
        switch playback.phase {
        case .ready:
            if let player = playback.player {
                MacVideoPlayer(player: player).accessibilityLabel("Video: " + video.filename)
            }
        case .failed(let message):
            VStack(spacing: 10) {
                Text(message).foregroundStyle(theme.muted).multilineTextAlignment(.center)
                if loader != nil { Button("Retry") { attempt += 1 }.buttonStyle(FormButtonStyle()) }
            }
            .font(.kit(size: 12)).padding(16)
        case .preparing(let written, let total):
            KitSpinner(Self.progress(written: written, total: total)).font(.kit(size: 12)).foregroundStyle(theme.muted)
        case .idle:
            Color.clear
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

/// Pause or Play for an animated image, in the image tab's header.
private struct PlaybackButton: View {
    @Environment(\.mica) private var theme
    let player: AnimatedImagePlayer

    var body: some View {
        let label = player.isPlaying ? "Pause" : "Play"
        Button { player.toggle() } label: {
            Group {
                if player.isPlaying { PauseGlyph().fill(theme.text) } else { PlayGlyph().fill(theme.text) }
            }
            .frame(width: 7, height: 8)
            .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label + " (Space)")
        .accessibilityLabel(label)
    }
}

/// Space plays or pauses an animated image while its tile has focus.
private struct PlaybackShortcut: View {
    let player: AnimatedImagePlayer

    var body: some View {
        Button("") { player.toggle() }.keyboardShortcut(.space, modifiers: [])
            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }
}

/// ‹ or › in the image tab's header.
private struct StepButton: View {
    @Environment(\.mica) private var theme
    let icon: Icon
    let label: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            IconView(icon, size: 12).frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(HoverFillButtonStyle())
        .foregroundStyle(enabled ? theme.text : theme.muted.opacity(0.5))
        .disabled(!enabled)
        .help(label + (icon == .caretLeft ? " (←)" : " (→)"))
        .accessibilityLabel(label)
    }
}

/// ← and → step through the gallery while its tile has focus.
private struct StepShortcuts: View {
    let gallery: ImageGallery

    var body: some View {
        Group {
            Button("") { gallery.step(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { gallery.step(1) }.keyboardShortcut(.rightArrow, modifiers: [])
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }
}

/// The gallery's images along the bottom of its tab, the shown one ringed.
struct ImageGalleryStrip: View {
    @Environment(\.mica) private var theme
    let gallery: ImageGallery
    static let thumbnail = CGSize(width: 56, height: 35)

    var body: some View {
        ScrollViewReader { reader in
            KitScrollView(.horizontal) {
                LazyHStack(spacing: 6) {
                    ForEach(Array(gallery.images.enumerated()), id: \.offset) { index, image in
                        Button { gallery.step(index - gallery.index) } label: {
                            GalleryStripThumbnail(image: image, loader: gallery.loader)
                                .frame(width: Self.thumbnail.width, height: Self.thumbnail.height)
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                                .padding(3)
                                .overlay {
                                    if index == gallery.index {
                                        RoundedRectangle(cornerRadius: 5).strokeBorder(theme.accent, lineWidth: 1)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(image.filename)
                        .accessibilityLabel(TranscriptGalleries.label(image, index: index, of: gallery.images.count))
                        .accessibilityAddTraits(index == gallery.index ? .isSelected : [])
                        .id(index)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 6)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
            .onChange(of: gallery.index, initial: true) { reader.scrollTo(gallery.index, anchor: .center) }
        }
        .frame(height: Self.thumbnail.height + 24)
    }
}

/// One small picture in the image tab's strip, or Play for a video, which
/// isn't fetched for it.
private struct GalleryStripThumbnail: View {
    @Environment(\.mica) private var theme
    @Environment(\.displayScale) private var scale
    let image: GalleryImage
    let loader: (any GalleryImageLoading)?
    @State private var picture: CGImage?

    private var pixels: Int { FilmstripLayout.decodePixels(points: ImageGalleryStrip.thumbnail.width, scale: scale) }

    var body: some View {
        theme.raised
            .overlay {
                if image.isVideo {
                    PlayGlyph().fill(theme.accent).frame(width: 9, height: 10)
                } else if let picture = picture ?? loader?.cachedThumbnail(image, maxPixel: pixels) {
                    Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: .fill)
                } else {
                    IconView(.image, size: 12).foregroundStyle(theme.muted)
                }
            }
            .clipped()
            .task(id: image.id) {
                guard !image.isVideo, picture == nil, let loader else { return }
                let decoded = try? await loader.thumbnail(image, maxPixel: pixels)
                if !Task.isCancelled { picture = decoded }
            }
            .onDisappear { picture = nil }
    }
}

/// A decoded image and the bytes it came from.
struct LoadedImage: @unchecked Sendable {
    let data: Data
    /// Its first frame, when it's animated.
    let cgImage: CGImage
    /// Its frames and timing, when it's an animated GIF, APNG or WebP.
    let animation: AnimatedImage?
    /// The image's own size in pixels, before any downsampling.
    let width: Int
    let height: Int

    /// Images larger than this on a side are downsampled for display.
    static let maximumSide = 8192
    /// Images of more pixels than this are downsampled for display, so one
    /// decode stays under about 128 MiB.
    static let maximumPixels = 32 * 1024 * 1024

    /// The bytes it holds: its decode and its file.
    var cost: Int { cgImage.bytesPerRow * cgImage.height + data.count }

    /// The longer side to decode an image of `width` × `height` pixels at.
    static func decodeSide(width: Int, height: Int) -> Int {
        let longer = max(width, height)
        let area = Double(width) * Double(height)
        let byArea = area > Double(maximumPixels) ? Int((Double(longer) * (Double(maximumPixels) / area).squareRoot()).rounded(.down)) : longer
        return max(1, min(longer, maximumSide, byArea))
    }

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = properties[kCGImagePropertyPixelWidth] as? Int,
              var height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        // EXIF orientations 5–8 swap the sides once the transform is applied.
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, orientation >= 5 { swap(&width, &height) }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.decodeSide(width: width, height: height),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary) else { return nil }
        self.data = data; cgImage = image; self.width = width; self.height = height
        animation = AnimatedImage(data: data)
    }
}

/// The viewer's zoom: fitted to the pane, or a fixed scale where 100% shows
/// one image pixel per point.
@MainActor @Observable
final class ImageZoom {
    static let range: ClosedRange<CGFloat> = 0.05...16
    static let steps: [CGFloat] = [0.05, 0.1, 0.25, 0.33, 0.5, 0.67, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8, 12, 16]

    /// Whether the image follows the pane's size.
    private(set) var fitted = true
    /// The current scale, which the canvas reports while fitted.
    var scale: CGFloat = 1
    /// Bumped when a command asks the canvas to apply `scale`.
    private(set) var request = 0

    func fit() { fitted = true; request += 1 }
    func actualSize() { set(1) }
    func step(by factor: CGFloat) { set(scale * factor) }
    func zoomIn() { set(Self.steps.first { $0 > scale + 0.001 } ?? Self.range.upperBound) }
    func zoomOut() { set(Self.steps.last { $0 < scale - 0.001 } ?? Self.range.lowerBound) }

    /// A pinch or scroll zoom the canvas already applied.
    func pinched(to value: CGFloat) { fitted = false; scale = value }

    private func set(_ value: CGFloat) {
        fitted = false
        scale = min(max(value, Self.range.lowerBound), Self.range.upperBound)
        request += 1
    }
}

/// The zoom's percentage, and Fit and 100% to choose between.
struct ZoomControls: View {
    @Environment(\.mica) private var theme
    let zoom: ImageZoom

    var body: some View {
        Text("\(Int((zoom.scale * 100).rounded()))%").font(.kit(size: 11).monospacedDigit())
            .foregroundStyle(theme.muted)
            .accessibilityLabel("Zoom \(Int((zoom.scale * 100).rounded())) percent")
        HStack(spacing: 2) {
            ZoomModeButton(title: "Fit", selected: zoom.fitted) { zoom.fit() }
                .help("Zoom to fit (⌘9)")
            ZoomModeButton(title: "100%", selected: !zoom.fitted && zoom.scale == 1) { zoom.actualSize() }
                .help("Actual size (⌘0)")
        }
    }
}

/// Preview's zoom keys, placed in a view's background while its tile has
/// focus.
struct ZoomShortcuts: View {
    let zoom: ImageZoom

    var body: some View {
        Group {
            Button("") { zoom.zoomIn() }.keyboardShortcut("=", modifiers: .command)
            Button("") { zoom.zoomIn() }.keyboardShortcut("+", modifiers: .command)
            Button("") { zoom.zoomOut() }.keyboardShortcut("-", modifiers: .command)
            Button("") { zoom.actualSize() }.keyboardShortcut("0", modifiers: .command)
            Button("") { zoom.fit() }.keyboardShortcut("9", modifiers: .command)
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }
}

private struct ZoomModeButton: View {
    @Environment(\.mica) private var theme
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(.kit(size: 11, weight: .medium))
                .foregroundStyle(selected ? theme.text : theme.muted)
                .padding(.horizontal, 8).frame(height: 22)
                .background(selected ? theme.hover : .clear, in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The image in a magnifying scroll view: centred when smaller than the
/// pane, panned by scrolling or dragging, zoomed by pinching.
struct ImageCanvas: NSViewRepresentable {
    @Environment(\.mica) private var theme
    let image: CGImage
    /// The image's size at 100%, in points. An image drawn at a higher
    /// resolution stays sharp up to the zoom that resolution allows.
    let size: CGSize
    let zoom: ImageZoom
    /// The checkerboard behind the image; one color twice draws none.
    let checker: (Color, Color)
    /// Whether enlarged pixels are smoothed, as a drawing's should be,
    /// rather than kept sharp, as a photo's or screenshot's are.
    var smoothsEnlarged = false
    /// Drawn over the image in its own points, zooming and panning with it.
    var overlay: AnyView? = nil
    /// Whether the overlay takes the pointer; otherwise clicks and drags
    /// reach the image beneath it.
    var overlayTakesPointer: @MainActor () -> Bool = { false }
    /// Use a mouse's vertical wheel to zoom instead of pan.
    var wheelZooms = false
    /// Let the transcript scroll through this canvas. Space-drag pans it.
    var inline = false

    func makeCoordinator() -> Coordinator { Coordinator(zoom: zoom) }

    func makeNSView(context: Context) -> ImageScrollView {
        let scroll = ImageScrollView(size: size, inline: inline)
        scroll.onResize = { [weak coordinator = context.coordinator] in coordinator?.refit() }
        context.coordinator.scroll = scroll
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.magnified),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: scroll)
        return scroll
    }

    func updateNSView(_ scroll: ImageScrollView, context: Context) {
        scroll.onWheelZoom = wheelZooms ? { [weak coordinator = context.coordinator] in coordinator?.magnified() } : nil
        scroll.useKitScrollers(theme)
        guard let document = scroll.documentView as? ImageDocumentView else { return }
        document.image = image
        document.checker = (NSColor(checker.0), NSColor(checker.1))
        document.smoothsEnlarged = smoothsEnlarged
        if document.frame.size != size {
            document.setFrameSize(size)
            context.coordinator.refit()
        }
        if let overlay {
            let host = document.subviews.compactMap { $0 as? ImageOverlayHost }.first ?? {
                let host = ImageOverlayHost(rootView: overlay)
                host.autoresizingMask = [.width, .height]
                document.addSubview(host)
                return host
            }()
            host.rootView = overlay
            host.takesPointer = overlayTakesPointer
            host.frame = document.bounds
        } else {
            document.subviews.compactMap { $0 as? ImageOverlayHost }.forEach { $0.removeFromSuperview() }
        }
        let coordinator = context.coordinator
        if coordinator.request != zoom.request {
            coordinator.request = zoom.request
            if zoom.fitted { coordinator.refit() }
            else {
                scroll.setMagnification(zoom.scale, centeredAt: CGPoint(x: scroll.documentVisibleRect.midX, y: scroll.documentVisibleRect.midY))
                if inline, zoom.scale != scroll.magnification {
                    let applied = scroll.magnification
                    let request = zoom.request
                    Task { @MainActor in
                        if zoom.request == request { zoom.pinched(to: applied) }
                    }
                }
            }
        }
        document.needsDisplay = true
    }

    @MainActor final class Coordinator: NSObject {
        let zoom: ImageZoom
        weak var scroll: NSScrollView?
        var request = -1

        init(zoom: ImageZoom) { self.zoom = zoom }

        /// Fits the image inside the pane's margin, never enlarging it past 100%.
        func refit() {
            guard zoom.fitted, let scroll, let document = scroll.documentView else { return }
            let margin: CGFloat = (scroll as? ImageScrollView)?.inline == true ? 14 : 20
            let available = CGSize(width: scroll.contentSize.width - margin * 2, height: scroll.contentSize.height - margin * 2)
            let size = document.frame.size
            guard available.width > 0, available.height > 0, size.width > 0, size.height > 0 else { return }
            let scale = min(1, available.width / size.width, available.height / size.height)
            scroll.magnification = max(scale, ImageZoom.range.lowerBound)
            let applied = scroll.magnification
            if zoom.scale != applied {
                let request = zoom.request
                Task { @MainActor in
                    if zoom.fitted, zoom.request == request { zoom.scale = applied }
                }
            }
        }

        @objc func magnified() {
            guard let scroll else { return }
            zoom.pinched(to: scroll.magnification)
        }
    }
}

/// An image's overlay, which lets the pointer through to the image unless
/// it takes it.
final class ImageOverlayHost: NSHostingView<AnyView> {
    var takesPointer: @MainActor () -> Bool = { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        takesPointer() ? super.hitTest(point) : nil
    }
}

/// Reports size changes for Fit and optionally magnifies on mouse-wheel input.
final class ImageScrollView: NSScrollView {
    private static let wheelZoomFactor: CGFloat = 1.2
    var onResize: (() -> Void)?
    var onWheelZoom: (() -> Void)?

    let inline: Bool

    init(size: CGSize, inline: Bool = false) {
        self.inline = inline
        super.init(frame: .zero)
        contentView = CenteringClipView()
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        minMagnification = ImageZoom.range.lowerBound
        maxMagnification = inline ? 3 : ImageZoom.range.upperBound
        documentView = ImageDocumentView(frame: CGRect(origin: .zero, size: size))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onResize?()
    }

    override func scrollWheel(with event: NSEvent) {
        if inline {
            nextResponder?.scrollWheel(with: event)
            return
        }
        if zoomForWheel(vertical: event.scrollingDeltaY, horizontal: event.scrollingDeltaX,
                        precise: event.hasPreciseScrollingDeltas, phase: event.phase.union(event.momentumPhase),
                        shifted: event.modifierFlags.contains(.shift), inverted: event.isDirectionInvertedFromDevice,
                        at: event.locationInWindow) { return }
        super.scrollWheel(with: event)
    }

    static var spaceIsDown: Bool { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Space)) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let target = super.hitTest(point)
        // Keep annotation clicks unchanged. Only a primary press with Space
        // held bypasses the annotation layer, for the duration of that drag.
        if inline, target != nil, NSApp.currentEvent?.type == .leftMouseDown,
           Self.spaceIsDown,
           let documentView, contentView.bounds.contains(contentView.convert(point, from: superview)) {
            return documentView
        }
        return target
    }

    /// Returns whether this scroll belongs to wheel zoom. Trackpad and
    /// horizontal scrolls keep their native panning behavior.
    func zoomForWheel(vertical: CGFloat, horizontal: CGFloat = 0, precise: Bool = false, phase: NSEvent.Phase = [],
                      shifted: Bool = false, inverted: Bool = false, at windowPoint: CGPoint) -> Bool {
        guard let onWheelZoom, !precise, phase.isEmpty, !shifted, horizontal == 0, vertical != 0 else { return false }
        // Undo natural scrolling's inversion so the physical wheel direction
        // always determines zoom direction.
        let zoomIn = (vertical > 0) != inverted
        let factor = Self.wheelZoomFactor
        let wanted = zoomIn ? magnification * factor : magnification / factor
        let scale = min(max(wanted, minMagnification), maxMagnification)
        if scale != magnification {
            setMagnification(scale, centeredAt: contentView.convert(windowPoint, from: nil))
            onWheelZoom()
        }
        // At a zoom limit a wheel tick still belongs to zoom, not pan.
        return true
    }
}

/// Keeps a document smaller than the visible area in its centre.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        let size = document.frame.size
        if rect.width > size.width { rect.origin.x = (size.width - rect.width) / 2 }
        if rect.height > size.height { rect.origin.y = (size.height - rect.height) / 2 }
        return rect
    }
}

/// Draws the image over a checkerboard of fixed on-screen size, and pans the
/// scroll view while dragged.
private final class ImageDocumentView: NSView {
    var image: CGImage?
    var checker: (NSColor, NSColor) = (.windowBackgroundColor, .controlBackgroundColor)
    var smoothsEnlarged = false
    private var dragStart: (point: CGPoint, origin: CGPoint)?

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let image else { return }
        let magnification = enclosingScrollView?.magnification ?? 1
        context.setFillColor(checker.0.cgColor)
        context.fill(bounds)
        if checker.0 != checker.1 {
            let square = 8 / magnification
            context.setFillColor(checker.1.cgColor)
            let firstColumn = Int(dirtyRect.minX / square), lastColumn = Int(dirtyRect.maxX / square)
            let firstRow = Int(dirtyRect.minY / square), lastRow = Int(dirtyRect.maxY / square)
            for row in firstRow...lastRow {
                for column in firstColumn...lastColumn where (row + column) % 2 == 1 {
                    context.fill(CGRect(x: CGFloat(column) * square, y: CGFloat(row) * square, width: square, height: square))
                }
            }
        }
        // Enlarged pixels stay sharp; reduced images are smoothed.
        context.interpolationQuality = magnification >= 2 && !smoothsEnlarged ? .none : .high
        context.saveGState()
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: bounds)
        context.restoreGState()
    }

    override func resetCursorRects() {
        if let scroll = enclosingScrollView, (scroll as? ImageScrollView)?.inline != true,
           scroll.documentVisibleRect.width < bounds.width || scroll.documentVisibleRect.height < bounds.height {
            addCursorRect(visibleRect, cursor: .openHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if (enclosingScrollView as? ImageScrollView)?.inline == true,
           !ImageScrollView.spaceIsDown { return }
        guard let clip = enclosingScrollView?.contentView else { return }
        dragStart = (event.locationInWindow, clip.bounds.origin)
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let scroll = enclosingScrollView else { return }
        let magnification = scroll.magnification
        let delta = CGPoint(x: (event.locationInWindow.x - start.point.x) / magnification,
                            y: (event.locationInWindow.y - start.point.y) / magnification)
        // Window coordinates rise upward; the flipped document's fall.
        scroll.contentView.scroll(to: CGPoint(x: start.origin.x - delta.x, y: start.origin.y + delta.y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func mouseUp(with event: NSEvent) {
        if dragStart != nil { NSCursor.pop() }
        dragStart = nil
    }
}
