import AppKit
import KitConversationUI
import SwiftUI

/// What a transcript does with its images: opens them in the image tab and
/// reports what went wrong copying or saving one.
struct TranscriptImageActions {
    var open: @MainActor (_ images: [GalleryImage], _ index: Int) -> Void
    var fail: @MainActor (_ message: String) -> Void
}

extension EnvironmentValues {
    /// The transcript's images, when it can load them.
    @Entry var transcriptImages: (any GalleryImageLoading)? = nil
    /// Opening and reporting, when the transcript sits in a workspace.
    @Entry var transcriptImageActions: TranscriptImageActions? = nil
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

    /// The images and videos a run's presenting calls showed, in call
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

/// Images shown together: one on its own with a caption, or several in a
/// filmstrip.
struct TranscriptGallery: View {
    let images: [GalleryImage]

    var body: some View {
        if images.count == 1 {
            TranscriptSingleImage(image: images[0])
        } else if images.count > 1 {
            TranscriptFilmstrip(images: images)
        }
    }
}

/// A lone image, up to 240 pt tall and never past its pixels, with its
/// caption, or its name and size, under it.
struct TranscriptSingleImage: View {
    @Environment(\.mica) private var theme
    @Environment(\.transcriptImages) private var loader
    let image: GalleryImage
    @State private var size: CGSize?

    private var byteCount: Int64? { loader?.cachedByteCount(image) }

    var body: some View {
        let shown = FilmstripLayout.singleSize(for: size ?? loader?.cachedPixelSize(image), width: .greatestFiniteMagnitude)
        VStack(alignment: .leading, spacing: 6) {
            GalleryTile(images: [image], index: 0, decodePoints: max(shown.width, shown.height))
                .aspectRatio(shown.width / shown.height, contentMode: .fit)
                .frame(maxWidth: shown.width, maxHeight: shown.height)
            Text(image.caption ?? ([image.filename] + [byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }].compactMap { $0 }).joined(separator: " · "))
                .font(.kit(size: 11)).foregroundStyle(theme.muted)
                .lineLimit(2).truncationMode(.middle)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: image.id) {
            guard size == nil, let loader else { return }
            let known = await loader.pixelSizes([image])[image.id]
            if !Task.isCancelled { size = known }
        }
    }
}

/// Several images in one row 150 pt tall, each as wide as its shape, that
/// scrolls sideways. ‹ and › over an edge page toward more beyond it.
struct TranscriptFilmstrip: View {
    @Environment(\.transcriptImages) private var loader
    let images: [GalleryImage]
    @State private var sizes: [String: CGSize] = [:]
    @State private var position = ScrollPosition(edge: .leading)
    @State private var extent = Extent()

    struct Extent: Equatable {
        var offset: CGFloat = 0, content: CGFloat = 0, viewport: CGFloat = 0
        var before: Bool { offset > 1 }
        var after: Bool { offset + viewport < content - 1 }
    }

    private func width(_ image: GalleryImage) -> CGFloat {
        FilmstripLayout.tileWidth(for: sizes[image.id] ?? loader?.cachedPixelSize(image))
    }

    var body: some View {
        KitScrollView(.horizontal) {
            LazyHStack(spacing: FilmstripLayout.spacing) {
                ForEach(Array(images.enumerated()), id: \.offset) { index, image in
                    let width = width(image)
                    GalleryTile(images: images, index: index, decodePoints: max(width, FilmstripLayout.height))
                        .frame(width: width, height: FilmstripLayout.height)
                }
            }
        }
        .scrollIndicators(.never)
        .scrollPosition($position)
        .onScrollGeometryChange(for: Extent.self) {
            Extent(offset: $0.contentOffset.x, content: $0.contentSize.width, viewport: $0.containerSize.width)
        } action: { _, value in extent = value }
        .frame(height: FilmstripLayout.height)
        .mask {
            HStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                    .frame(width: extent.before ? 48 : 0)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: extent.after ? 48 : 0)
            }
        }
        .overlay(alignment: .leading) {
            if extent.before { FilmstripPageButton(forward: false) { page(-1) }.padding(.leading, 6) }
        }
        .overlay(alignment: .trailing) {
            if extent.after { FilmstripPageButton(forward: true) { page(1) }.padding(.trailing, 6) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TranscriptGalleries.describe(images))
        .task(id: images) {
            guard let loader else { return }
            let known = await loader.pixelSizes(images)
            if !Task.isCancelled { sizes = known }
        }
    }

    /// Scrolls by most of the strip's width.
    private func page(_ direction: CGFloat) {
        let target = min(max(0, extent.offset + direction * max(1, extent.viewport - 48)), max(0, extent.content - extent.viewport))
        withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(x: target) }
    }
}

/// ‹ or › over the filmstrip's edge.
private struct FilmstripPageButton: View {
    @Environment(\.mica) private var theme
    let forward: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            IconView(forward ? .caretRight : .caretLeft, size: 12)
                .foregroundStyle(theme.text)
                .frame(width: 28, height: 28)
                .background(theme.raised, in: Circle())
                .overlay { Circle().strokeBorder(theme.border, lineWidth: 1) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(forward ? "Show more images" : "Show earlier images")
        .accessibilityLabel(forward ? "Next images" : "Previous images")
    }
}

/// One item in a gallery. An image shows its picture, filling the frame
/// it's given, or a placeholder of that size while it loads, or the reason
/// it didn't with Retry. A video shows Play over the raised fill and its
/// name, and is never fetched for its tile. A click opens the gallery at
/// this item, where a video starts playing.
struct GalleryTile: View {
    @Environment(\.mica) private var theme
    @Environment(\.displayScale) private var scale
    @Environment(\.transcriptImages) private var loader
    @Environment(\.transcriptImageActions) private var actions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.paneVisibility) private var paneVisibility
    /// The gallery, which the viewer steps through.
    let images: [GalleryImage]
    let index: Int
    /// The tile's longer side in points, which sets the decode's size.
    let decodePoints: CGFloat
    @State private var picture: CGImage?
    @State private var failure: String?
    @State private var attempt = 0
    @State private var hovering = false
    /// The image's frames, when it's animated.
    @State private var animation: AnimatedImage?
    /// Loops an animated image while it can be seen, unless Reduce Motion is on.
    @State private var player: AnimatedImagePlayer?
    @State private var onScreen = false
    @State private var scrolledIn = true

    private var image: GalleryImage { images[index] }
    private var pixels: Int { FilmstripLayout.decodePixels(points: decodePoints, scale: scale) }
    private var shown: CGImage? { picture ?? loader?.cachedThumbnail(image, maxPixel: pixels) }

    /// Whether a click opens the gallery here.
    private var opens: Bool { actions != nil && (image.isVideo || shown != nil) }
    /// Whether an animated tile may advance: in the window, scrolled into
    /// view, and in a pane that shows.
    private var playable: Bool { onScreen && scrolledIn && (paneVisibility?.isVisible ?? true) }

    var body: some View {
        Button(action: activate) { content }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .pointerStyle(opens ? TranscriptClickable.imagePreview.pointerStyle : nil)
            .help(image.filename)
            .contextMenu { if image.isVideo || shown != nil { menu } }
            .accessibilityLabel(TranscriptGalleries.label(image, index: index, of: images.count))
            .accessibilityValue(image.caption ?? "")
            .accessibilityHint(hint)
            .task(id: Request(id: image.id, pixels: pixels, attempt: attempt, store: loader.map { ObjectIdentifier($0) })) {
                failure = nil
                // A video's tile is drawn without its file.
                guard !image.isVideo else { return }
                guard let loader else { failure = "Image unavailable"; return }
                do {
                    if let cached = loader.cachedThumbnail(image, maxPixel: pixels) {
                        picture = cached
                    } else {
                        let decoded = try await loader.thumbnail(image, maxPixel: pixels)
                        guard !Task.isCancelled else { return }
                        picture = decoded
                    }
                }
                catch is CancellationError { return } catch { if !Task.isCancelled { failure = error.localizedDescription }; return }
                // The still shows first; an animated one starts once its file is read.
                let animation = try? await loader.animation(image)
                guard !Task.isCancelled else { return }
                self.animation = animation
                makePlayer()
            }
            .background { OnScreenReader { onScreen = $0 } }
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
    /// Reduce Motion, where the image tab plays it on request.
    private func makePlayer() {
        player?.isActive = false
        guard let animation, !reduceMotion else { player = nil; return }
        let player = AnimatedImagePlayer(image: animation, maxPixel: pixels, playing: true, first: shown)
        player.isActive = playable
        self.player = player
    }

    private struct Request: Equatable { let id: String; let pixels: Int; let attempt: Int; let store: ObjectIdentifier? }

    private var hint: String {
        if image.isVideo { return "Plays the video in a viewer beside the transcript" }
        return failure != nil ? "Tries loading the image again" : "Opens the image in a viewer beside the transcript"
    }

    /// The raised fill sizes the tile to its frame; the picture fills it
    /// and is cut to it.
    private var content: some View {
        theme.raised
            .overlay {
                if image.isVideo {
                    GalleryVideoTileFace(filename: image.filename)
                } else if let shown {
                    Image(decorative: player?.frame ?? shown, scale: 1).resizable().aspectRatio(contentMode: .fill)
                } else if let failure {
                    VStack(spacing: 6) {
                        IconView(.image, size: 16).foregroundStyle(theme.muted)
                        Text(failure).font(.kit(size: 11)).foregroundStyle(theme.muted)
                            .multilineTextAlignment(.center).lineLimit(2)
                        if loader != nil { Text("Retry").font(.kit(size: 11)).foregroundStyle(theme.accent) }
                    }
                    .padding(8)
                } else {
                    KitSpinner().foregroundStyle(theme.muted)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let animation, shown != nil { AnimatedImageBadge(animation.format, size: 10) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay {
                if hovering && opens {
                    RoundedRectangle(cornerRadius: 3).strokeBorder(theme.accent, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
    }

    private func activate() {
        if image.isVideo { actions?.open(images, index); return }
        if failure != nil { picture = nil; attempt += 1; return }
        guard shown != nil else { return }
        actions?.open(images, index)
    }

    @ViewBuilder private var menu: some View {
        if image.isVideo {
            // Saving a video goes through its player's loader, in the viewer.
            if actions != nil { Button("Play Video") { actions?.open(images, index) } }
        } else {
            imageMenu
        }
    }

    @ViewBuilder private var imageMenu: some View {
        if actions != nil { Button("Open Image") { actions?.open(images, index) } }
        Button("Copy Image") { withData { data in
            guard let picture = NSImage(data: data) else { throw TranscriptAttachmentStore.Failure.invalidImage }
            ImagePasteboard.write(picture, file: data, animation: AnimatedImage(data: data))
        } }
        Button("Save Image As…") { save() }
        Divider()
        Button("Open in Preview") { withData { data in try GalleryFiles.openInPreview(data, image: image) } }
    }

    private func withData(_ use: @escaping @MainActor (Data) throws -> Void) {
        guard let loader else { return }
        let image = image, actions = actions
        Task {
            do { try use(try await loader.data(image)) }
            catch is CancellationError {}
            catch { actions?.fail("Couldn’t use \(image.filename): " + error.localizedDescription) }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = URL(fileURLWithPath: image.filename).lastPathComponent
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            withData { data in try data.write(to: url, options: .atomic) }
        }
    }
}

/// A video tile's face: Play in the accent, its name under it.
struct GalleryVideoTileFace: View {
    @Environment(\.mica) private var theme
    let filename: String

    var body: some View {
        VStack(spacing: 8) {
            PlayGlyph().fill(theme.accent).frame(width: 14, height: 16)
            Text(filename).font(.kit(size: 11)).foregroundStyle(theme.muted)
                .lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 8)
        .accessibilityHidden(true)
    }
}

/// ▶, pointing right, filling its frame.
struct PlayGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}

/// ❚❚, two bars filling their frame.
struct PauseGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let bar = rect.width * 0.36
        let radius = bar * 0.25
        return Path { path in
            path.addRoundedRect(in: CGRect(x: rect.minX, y: rect.minY, width: bar, height: rect.height),
                                cornerSize: CGSize(width: radius, height: radius))
            path.addRoundedRect(in: CGRect(x: rect.maxX - bar, y: rect.minY, width: bar, height: rect.height),
                                cornerSize: CGSize(width: radius, height: radius))
        }
    }
}

/// Copies an image. An animated one keeps its file, so apps that play it
/// get every frame, beside a still picture for those that don't.
enum ImagePasteboard {
    @MainActor static func write(_ picture: NSImage, file: Data, animation: AnimatedImage?, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        guard let animation else {
            pasteboard.writeObjects([picture])
            return
        }
        let item = NSPasteboardItem()
        item.setData(file, forType: NSPasteboard.PasteboardType(animation.format.typeIdentifier))
        if let tiff = picture.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        pasteboard.writeObjects([item])
    }
}

/// Temporary copies of transcript images, for other apps to open.
enum GalleryFiles {
    /// Writes the image under its own name in a folder of its own, so two
    /// images with one name don't overwrite each other.
    static func temporaryCopy(_ data: Data, image: GalleryImage) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Kit Images", isDirectory: true)
            .appendingPathComponent(image.id, isDirectory: true)
        let name = URL(fileURLWithPath: image.filename).lastPathComponent
        let url = folder.appendingPathComponent(name.isEmpty ? image.id : name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    @MainActor static func openInPreview(_ data: Data, image: GalleryImage) throws {
        let url = try temporaryCopy(data, image: image)
        let configuration = NSWorkspace.OpenConfiguration()
        if let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") {
            NSWorkspace.shared.open([url], withApplicationAt: preview, configuration: configuration)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}

/// A message's or tool call's attachments: its images as a gallery, then
/// its other files as cards.
struct TranscriptAttachments: View {
    let attachments: [TranscriptAttachment]
    var body: some View {
        let parts = TranscriptGalleries.split(attachments)
        if !parts.images.isEmpty { TranscriptGallery(images: parts.images) }
        ForEach(Array(parts.others.enumerated()), id: \.offset) { _, reference in
            TranscriptAttachmentCard(reference: reference)
        }
    }
}

private struct TranscriptAttachmentCard: View {
    @Environment(\.mica) private var theme
    @Environment(\.transcriptAttachments) private var store
    let reference: TranscriptAttachment
    @State private var content: TranscriptAttachmentStore.Content?
    @State private var error: String?
    @State private var attempt = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(content?.info.filename ?? reference.filename,
                      icon: reference.isImage || reference.mediaType?.hasPrefix("image/") == true ? .image : .file)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if let content {
                    Text(ByteCountFormatter.string(fromByteCount: content.info.size, countStyle: .file))
                        .foregroundStyle(theme.muted)
                    Button("Save As…") { save(content) }.buttonStyle(HoverFillButtonStyle())
                }
            }.font(.kit(size: 12))
            if let image = content?.image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxHeight: 240)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Image preview: " + (content?.info.filename ?? reference.filename))
            } else if let text = content?.text {
                KitScrollView {
                    Text(text).font(.kit(size: 11, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: min(160, CGFloat(text.split(separator: "\n", omittingEmptySubsequences: false).count) * 16 + 4))
                if content?.truncated == true { Text("Preview truncated · Save As to read the complete file").foregroundStyle(theme.muted) }
            } else if content != nil {
                Text("Preview unavailable · Save As to open this file").foregroundStyle(theme.muted)
            }
            if let error {
                HStack {
                    Text(error).foregroundStyle(theme.muted)
                    if store != nil && reference.id != nil { Button("Retry") { attempt += 1 }.buttonStyle(HoverFillButtonStyle()) }
                }
            } else if content == nil {
                HStack { KitSpinner(); Text("Loading attachment…").foregroundStyle(theme.muted) }
            }
        }.font(.kit(size: 11)).foregroundStyle(theme.text).padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.raised, in: RoundedRectangle(cornerRadius: 8))
            .task(id: Request(reference: reference, server: store?.client.serverID, session: store?.session, attempt: attempt)) {
                content = nil; error = nil
                guard let store else { error = "Attachment unavailable"; return }
                do { content = try await store.load(reference) }
                catch is CancellationError {} catch { self.error = error.localizedDescription }
            }
    }
    private struct Request: Equatable { let reference: TranscriptAttachment; let server: String?; let session: String?; let attempt: Int }
    private func save(_ content: TranscriptAttachmentStore.Content) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = URL(fileURLWithPath: content.info.filename).lastPathComponent
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try content.data.write(to: url, options: .atomic) }
            catch { self.error = "Couldn’t save attachment: " + error.localizedDescription }
        }
    }
}

private struct TranscriptAttachmentsKey: EnvironmentKey {
    static let defaultValue: TranscriptAttachmentStore? = nil
}
extension EnvironmentValues {
    var transcriptAttachments: TranscriptAttachmentStore? {
        get { self[TranscriptAttachmentsKey.self] }
        set { self[TranscriptAttachmentsKey.self] = newValue }
    }
    /// Opens a Mermaid diagram, by its source, in a diagram tab, when the
    /// transcript sits in a workspace.
    @Entry var openMermaidDiagram: (@MainActor (String) -> Void)? = nil
}
