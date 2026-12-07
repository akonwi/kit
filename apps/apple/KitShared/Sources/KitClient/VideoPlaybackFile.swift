import AVFoundation
import Foundation
import os

/// A private, bounded copy that AVFoundation can seek without a server URL or credentials.
/// Keep it alive as long as a player or export is using it.
public final class VideoPlaybackFile: Sendable {
    public static let maxBytes: Int64 = 64 << 20

    public enum Failure: LocalizedError, Equatable {
        case tooLarge, unsupported, busy

        public var errorDescription: String? {
            switch self {
            case .tooLarge: "Video exceeds the 64 MiB playback limit."
            case .unsupported: "Use an MP4 with H.264 video and optional AAC audio."
            case .busy: "Close another video and try again."
            }
        }
    }

    public let id = UUID()
    private let url: URL
    private let directory: URL

    private final class Pool: Sendable {
        private let slots = OSAllocatedUnfairLock(initialState: 0)

        func take() throws {
            try slots.withLock {
                guard $0 < 4 else { throw Failure.busy }
                $0 += 1
            }
        }

        func release() { slots.withLock { $0 -= 1 } }
    }

    private static let pool = Pool()

    private init() throws {
        try Self.pool.take()
        let directory: URL
        do {
            directory = try VideoTemporaryDirectory.make()
        } catch {
            Self.pool.release()
            throw error
        }
        self.directory = directory
        self.url = directory.appendingPathComponent("video.mp4")
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
        Self.pool.release()
    }

    public static func namesVideo(_ path: String) -> Bool {
        (path as NSString).pathExtension.lowercased() == "mp4"
    }

    /// Loads a workspace or host file using the authenticated file transport, never
    /// passing a server URL directly to AVFoundation. A partial or changed copy is not playable.
    public static func download(_ target: FileDownloadTarget, session: String, client: any FileDownloadClient,
                                progress: (@Sendable (Int64, Int64?) -> Void)? = nil) async throws -> VideoPlaybackFile {
        try await prepare { url in
            let result = try await client.downloadFile(session, target: target, cachedRevision: nil, maxBytes: maxBytes,
                                                       to: url, progress: progress)
            guard !result.truncated, (result.info.size ?? result.bytes) <= maxBytes else { throw Failure.tooLarge }
            guard !result.notModified, result.info.size == result.bytes, let revision = result.info.revision else {
                throw Failure.unsupported
            }
            let current = try await client.checkFile(session, target: target)
            guard current.revision == revision, current.path == result.info.path else { throw FileDownloadError.response(409) }
        }
    }

    /// Stages a video through an authenticated, streaming writer. The writer must
    /// cancel the transfer before it exceeds `maxBytes`; the final size is checked again.
    public static func prepare(write: @Sendable (URL) async throws -> Void) async throws -> VideoPlaybackFile {
        try Task.checkCancellation()
        let file = try VideoPlaybackFile()
        try await write(file.url)
        try Task.checkCancellation()
        let values = try file.url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0 else { throw Failure.unsupported }
        guard Int64(bytes) <= maxBytes else { throw Failure.tooLarge }
        try await file.checkPlayable()
        try Task.checkCancellation()
        return file
    }

    /// Disallow external track references even from a locally staged file.
    private func asset() -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    private func checkPlayable() async throws {
        let asset = asset()
        do {
            let (playable, duration) = try await asset.load(.isPlayable, .duration)
            guard playable, duration.seconds.isFinite, duration.seconds > 0 else { throw Failure.unsupported }
            let video = try await asset.loadTracks(withMediaType: .video)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            guard video.count == 1, audio.count <= 1, let track = video.first else { throw Failure.unsupported }
            let formats = try await track.load(.formatDescriptions)
            guard !formats.isEmpty, formats.allSatisfy({
                let size = CMVideoFormatDescriptionGetDimensions($0)
                return CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 &&
                    size.width > 0 && size.height > 0 && max(size.width, size.height) <= 4096
            }) else { throw Failure.unsupported }
            for track in audio {
                let formats = try await track.load(.formatDescriptions)
                guard !formats.isEmpty, formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kAudioFormatMPEG4AAC }) else {
                    throw Failure.unsupported
                }
            }
        } catch {
            try Task.checkCancellation()
            throw Failure.unsupported
        }
    }

    @MainActor public func makePlayer() -> AVPlayer {
        AVPlayer(playerItem: AVPlayerItem(asset: asset()))
    }
}

/// Private staging for playback and multipart uploads. Reap interrupted copies
/// on first use without touching a fresh directory owned by another instance.
enum VideoTemporaryDirectory {
    private static let root: Result<URL, any Error> = Result {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("KitVideoStaging", isDirectory: true)
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
#if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
#endif
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for entry in (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let date = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date < cutoff { try? manager.removeItem(at: entry) }
        }
        return directory
    }

    static func make() throws -> URL {
        let directory = try root.get().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }
}
