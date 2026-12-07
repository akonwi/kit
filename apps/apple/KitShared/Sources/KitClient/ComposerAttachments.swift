import CoreGraphics
import Foundation
import ImageIO
import Observation

/// A draft owns upload tasks and bytes independently of composer view lifetime.
@MainActor @Observable
public final class ComposerAttachments {
    public struct Item: Identifiable {
        public let id: UUID
        public var filename: String
        public var data: Data?
        /// An image's thumbnail, at most 320 pixels on its longer side.
        public var preview: CGImage?
        public var uploaded: WireAttachmentInfo?
        public var error: String?
        public var busy = true
        /// Whether the prepared file is an image; false until preparation finishes.
        public var isImage = false
        public var isVideo: Bool { VideoPlaybackFile.namesVideo(filename) }
        fileprivate var videoSource: URL?
        public var canRetry: Bool { data != nil || videoSource != nil }

        public init(id: UUID, filename: String, data: Data? = nil, preview: CGImage? = nil,
                    uploaded: WireAttachmentInfo? = nil, error: String? = nil, busy: Bool = true, isImage: Bool = false) {
            self.id = id; self.filename = filename; self.data = data; self.preview = preview
            self.uploaded = uploaded; self.error = error; self.busy = busy; self.isImage = isImage
        }
    }
    public var items: [Item] = []
    public var error: String?
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    public init() {}
    public static func uniqueIDs(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
    public var readyIDs: [String] { items.compactMap { $0.uploaded?.id } }
    public var hasVideo: Bool { items.contains(where: \.isVideo) }
    public var ready: Bool { items.allSatisfy { $0.uploaded != nil } }
    deinit { for task in tasks.values { task.cancel() } }

    public func remove(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        items.removeAll { $0.id == id }
    }
    public func acknowledge(_ ids: [String]) {
        for item in items where item.uploaded.map({ ids.contains($0.id) }) == true { remove(item.id) }
    }
    /// Reserve a visible, non-sendable slot before an asynchronous pasteboard provider resolves.
    public func reserve(filename: String) -> UUID? {
        guard items.count < 8 else { error = "A message can contain up to eight attachments."; return nil }
        error = nil
        let id = UUID()
        items.append(Item(id: id, filename: filename))
        return id
    }
    public func failReserved(_ id: UUID, error: Error) { fail(id, error: error) }

    /// Adds a file. `imageRejectingModel` names the session's model when it accepts no
    /// images; a prepared image is then removed with a notice instead of uploaded.
    public func add(url: URL, client: any ComposerClient, session: String, reserved id: UUID? = nil,
             imageRejectingModel: @escaping @MainActor () -> String? = { nil }) {
        if VideoPlaybackFile.namesVideo(url.path) {
            guard let id = id ?? reserve(filename: url.lastPathComponent),
                  let index = items.firstIndex(where: { $0.id == id }) else { return }
            guard !items.contains(where: { $0.id != id && $0.isVideo }) else {
                fail(id, error: MutationNotSent(reason: "Attach one video per message."))
                return
            }
            items[index].filename = url.lastPathComponent
            items[index].videoSource = url
            retry(id, client: client, session: session)
            return
        }
        add(filename: url.lastPathComponent, client: client, session: session, reserved: id, imageRejectingModel: imageRejectingModel) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw MutationNotSent(reason: "Choose a regular file.")
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            return try file.read(upToCount: 10 * 1024 * 1024 + 1) ?? Data()
        }
    }
    public func add(filename: String, data: Data, client: any ComposerClient, session: String, reserved id: UUID? = nil,
             imageRejectingModel: @escaping @MainActor () -> String? = { nil }) {
        add(filename: filename, client: client, session: session, reserved: id, imageRejectingModel: imageRejectingModel) { data }
    }
    private func add(filename: String, client: any ComposerClient, session: String, reserved reservedID: UUID?,
                     imageRejectingModel: @escaping @MainActor () -> String?, read: @escaping @Sendable () throws -> Data) {
        let id: UUID
        if let reservedID {
            guard items.contains(where: { $0.id == reservedID }) else { return }
            id = reservedID
        } else {
            guard let newID = reserve(filename: filename) else { return }
            id = newID
        }
        if VideoPlaybackFile.namesVideo(filename) {
            fail(id, error: MutationNotSent(reason: "Choose the MP4 using Attach File."))
            return
        }
        tasks[id] = Task { [weak self] in
            do {
                let prepared = try await Task.detached { try Self.prepare(read(), filename: filename) }.value
                try Task.checkCancellation()
                guard let self, let index = self.items.firstIndex(where: { $0.id == id }) else { return }
                if prepared.isImage, let model = imageRejectingModel() {
                    self.remove(id)
                    self.error = "\(model) doesn’t accept images, so \(prepared.filename) wasn’t attached."
                    return
                }
                guard self.items.compactMap(\.data).reduce(prepared.data.count, { $0 + $1.count }) <= 20 * 1024 * 1024 else {
                    throw MutationNotSent(reason: "Attachments must total 20 MB or less.")
                }
                self.items[index].filename = prepared.filename
                self.items[index].data = prepared.data
                self.items[index].preview = prepared.preview
                self.items[index].isImage = prepared.isImage
                await self.upload(id, client: client, session: session)
            } catch is CancellationError {} catch { self?.fail(id, error: error) }
        }
    }
    private struct Prepared: Sendable {
        let filename: String
        let data: Data
        let preview: CGImage?
        let isImage: Bool
    }
    nonisolated private static func prepare(_ input: Data, filename: String) throws -> Prepared {
        guard !input.isEmpty, input.count <= 10 * 1024 * 1024 else {
            throw MutationNotSent(reason: "Choose a nonempty image up to 10 MB, or a text file up to 1 MB.")
        }
        guard let source = CGImageSourceCreateWithData(input as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            guard input.count <= 1024 * 1024, !input.contains(0), String(data: input, encoding: .utf8) != nil else {
                throw MutationNotSent(reason: "Attach a PNG, JPEG, GIF, WebP, or UTF-8 text file up to 1 MB.")
            }
            return Prepared(filename: filename, data: input, preview: nil, isImage: false)
        }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 12_000_000 else {
            throw MutationNotSent(reason: "Images must be at most 8192 pixels per side and 12 megapixels.")
        }
        var data = input, name = filename
        if let type = CGImageSourceGetType(source) as String?,
           !["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp"].contains(type) {
            let converted = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(converted, "public.png" as CFString, 1, nil) else {
                throw MutationNotSent(reason: "Couldn’t prepare the image for upload.")
            }
            CGImageDestinationAddImageFromSource(destination, source, 0, nil)
            guard CGImageDestinationFinalize(destination), converted.length <= 10 * 1024 * 1024 else {
                throw MutationNotSent(reason: "The converted image exceeds the 10 MB attachment limit.")
            }
            data = converted as Data
            name = (filename as NSString).deletingPathExtension + ".png"
        }
        let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 320] as CFDictionary)
        return Prepared(filename: name, data: data, preview: preview, isImage: true)
    }
    public func retry(_ id: UUID, client: any ComposerClient, session: String) {
        guard items.first(where: { $0.id == id })?.canRetry == true else { return }
        tasks[id]?.cancel()
        tasks[id] = Task { [weak self] in await self?.upload(id, client: client, session: session) }
    }
    private func upload(_ id: UUID, client: any ComposerClient, session: String) async {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].busy = true; items[index].error = nil
        let filename = items[index].filename
        do {
            let info: WireAttachmentInfo
            if let source = items[index].videoSource {
                info = try await client.uploadVideo(session, file: source)
            } else if let data = items[index].data {
                info = try await client.upload(session, filename: filename, data: data)
            } else { return }
            try Task.checkCancellation()
            guard let index = items.firstIndex(where: { $0.id == id }) else { return }
            items[index].uploaded = info; items[index].busy = false
            items[index].videoSource = nil
        } catch is CancellationError {} catch { fail(id, error: error) }
        tasks[id] = nil
    }
    private func fail(_ id: UUID, error: Error) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].error = error.localizedDescription; items[index].busy = false
        tasks[id] = nil
    }
}
