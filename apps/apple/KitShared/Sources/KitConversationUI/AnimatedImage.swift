import CoreGraphics
import Foundation
import ImageIO
import Observation
import SwiftUI

/// An animated GIF, APNG or WebP, read with ImageIO: how many frames it
/// has, how long each shows, and how many times it plays. It holds the
/// file, not its frames; each frame is decoded when asked for, composited
/// over the frames before it as the file's disposal says.
public final class AnimatedImage: @unchecked Sendable {
    /// The animated formats ImageIO reads, by what a badge calls them.
    public enum Format: String, Sendable {
        case gif = "GIF"
        case apng = "APNG"
        case webp = "WebP"

        /// Its uniform type identifier.
        public var typeIdentifier: String {
            switch self {
            case .gif: "com.compuserve.gif"
            case .apng: "public.png"
            case .webp: "org.webmproject.webp"
            }
        }
    }

    public let format: Format
    /// How long each frame shows, in seconds, as browsers time them: a
    /// delay of 10 ms or less shows for 100 ms.
    public let delays: [TimeInterval]
    /// How many times it plays through; 0 plays forever.
    public let plays: Int
    /// Its size in pixels.
    public let width: Int
    public let height: Int
    public var frameCount: Int { delays.count }

    /// The most pixels a frame is decoded at, so two frames in memory stay
    /// under about 64 MiB however large the file.
    public static let maximumFramePixels = 8 * 1024 * 1024

    private let source: CGImageSource
    /// ImageIO composites a frame from the ones before it, so frames are
    /// decoded one at a time.
    private let lock = NSLock()

    /// The longest a frame shows, whatever the file says.
    public static let maximumDelay: TimeInterval = 3600

    /// Reads `data` off the caller's actor, or nil unless it's an animated
    /// GIF, APNG or WebP. Cancelling the caller stops the read.
    public static func read(_ data: Data) async -> AnimatedImage? {
        AnimatedImage(data: data)
    }

    /// Reads `data`, or nil unless it's an animated GIF, APNG or WebP of
    /// more than one frame. A read in a cancelled task stops early.
    public init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              let format = Self.format(type) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1,
              let first = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = first[kCGImagePropertyPixelWidth] as? Int,
              let height = first[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
        let keys = Self.keys(format)
        let file = (CGImageSourceCopyProperties(source, nil) as? [CFString: Any])?[keys.dictionary] as? [CFString: Any]
        var delays: [TimeInterval] = []
        delays.reserveCapacity(count)
        for index in 0..<count {
            if Task.isCancelled { return nil }
            let properties = (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[keys.dictionary]
                as? [CFString: Any]
            delays.append(Self.delay(unclamped: (properties?[keys.unclampedDelay] as? NSNumber)?.doubleValue,
                                     clamped: (properties?[keys.delay] as? NSNumber)?.doubleValue))
        }
        self.source = source
        self.format = format
        self.delays = delays
        // ImageIO counts plays, as browsers do: a GIF without a loop count plays once.
        plays = max(0, (file?[keys.loopCount] as? NSNumber)?.intValue ?? 1)
        self.width = width
        self.height = height
    }

    /// The frame at `index`, at most `maxPixel` on its longer side and
    /// never larger than the image, or nil when it can't be decoded.
    public func frame(_ index: Int, maxPixel: Int) -> CGImage? {
        guard delays.indices.contains(index) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, min(maxPixel, max(width, height))),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// The longer side to decode frames at for a viewer that would show
    /// the image at `side` pixels, within `maximumFramePixels`.
    public func frameSide(within side: Int) -> Int {
        let longer = max(width, height)
        let area = Double(width) * Double(height)
        let byArea = area > Double(Self.maximumFramePixels)
            ? Int((Double(longer) * (Double(Self.maximumFramePixels) / area).squareRoot()).rounded(.down)) : longer
        return max(1, min(longer, side, byArea))
    }

    /// Whether a file of `mediaType`, or named `filename` when its type
    /// isn't known, may be animated and is worth reading to find out.
    public static func mayAnimate(mediaType: String?, filename: String) -> Bool {
        if let mediaType, let essence = mediaType.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
           !essence.isEmpty {
            return ["image/gif", "image/png", "image/apng", "image/webp"].contains(essence)
        }
        return ["gif", "png", "apng", "webp"].contains((filename as NSString).pathExtension.lowercased())
    }

    /// How long a frame shows: browsers show a delay of 10 ms or less,
    /// which many GIFs give to mean "as fast as possible", for 100 ms. A
    /// delay that isn't a number shows as that too, and none shows for
    /// longer than `maximumDelay`.
    public static func delay(unclamped: Double?, clamped: Double?) -> TimeInterval {
        let value = unclamped ?? clamped ?? 0
        guard value.isFinite, value >= 0.011 else { return 0.1 }
        return min(value, maximumDelay)
    }

    private static func format(_ type: String) -> Format? {
        [Format.gif, .apng, .webp].first { $0.typeIdentifier == type }
    }

    private static func keys(_ format: Format) -> (dictionary: CFString, delay: CFString, unclampedDelay: CFString, loopCount: CFString) {
        switch format {
        case .gif:
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFUnclampedDelayTime,
             kCGImagePropertyGIFLoopCount)
        case .apng:
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGUnclampedDelayTime,
             kCGImagePropertyAPNGLoopCount)
        case .webp:
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPDelayTime, kCGImagePropertyWebPUnclampedDelayTime,
             kCGImagePropertyWebPLoopCount)
        }
    }
}

/// Plays an `AnimatedImage`: shows each frame for its delay, as many times
/// as the file says, decoding the next frame off the main actor while the
/// current one shows, so it holds two frames at most. It advances only
/// while it's playing, which Play and Pause decide, and active, which its
/// view decides: shown and on screen, in a visible window on the Mac and
/// an active app on iPhone. Anything else stops its clock and keeps the
/// frame it shows. A play counts once its last frame has shown for its
/// delay, so stopping the clock never loses one.
@MainActor @Observable
public final class AnimatedImagePlayer {
    public let image: AnimatedImage
    /// The longer side frames are decoded at.
    public let maxPixel: Int
    /// The frame to draw, or nil until one is decoded.
    public private(set) var frame: CGImage?
    public private(set) var index = 0
    /// Whether it plays while active. It stops by itself after the file's
    /// last play, on its last frame.
    public private(set) var isPlaying: Bool
    /// Whether it may advance now. Its view sets this.
    public var isActive = false {
        didSet { if isActive != oldValue { schedule() } }
    }

    /// The clock under way, cancelled when replaced, stopped, or when the
    /// player itself goes.
    @ObservationIgnored private var clock: Clock?
    @ObservationIgnored private var completedPlays = 0
    @ObservationIgnored private let decoder: AnimatedFrameDecoder
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    /// - Parameters:
    ///   - playing: Whether it starts playing once active; false where
    ///     Reduce Motion is on.
    ///   - first: The first frame, when the view already decoded it.
    ///   - sleep: Waits out a frame's delay; tests replace it.
    public init(image: AnimatedImage, maxPixel: Int, playing: Bool, first: CGImage? = nil,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.image = image
        self.maxPixel = maxPixel
        isPlaying = playing
        frame = first
        decoder = AnimatedFrameDecoder(image: image, maxPixel: maxPixel)
        self.sleep = sleep
    }

    /// Whether it played through as many times as the file says.
    public var finished: Bool { image.plays > 0 && completedPlays >= image.plays }

    /// Plays from where it is, or from the start once it finished.
    public func play() {
        if finished {
            completedPlays = 0
            index = 0
            frame = nil
        }
        isPlaying = true
        schedule()
    }

    public func pause() {
        isPlaying = false
        schedule()
    }

    public func toggle() { isPlaying ? pause() : play() }

    /// Decodes the frame shown, when there's none yet, without playing.
    public func prepare() async {
        guard frame == nil else { return }
        let index = index
        let decoded = await decoder.frame(index)
        if frame == nil, self.index == index { frame = decoded }
    }

    private func schedule() {
        clock = nil
        guard isPlaying, isActive else { return }
        // The clock holds the player weakly between frames, so a player
        // its view let go stops at the next frame.
        clock = Clock(Task { [weak self] in
            await self?.prepare()
            var shownAt = ContinuousClock.now
            while !Task.isCancelled {
                guard let step = self?.nextStep() else { return }
                // The last frame of the last play needs no next frame.
                let decoded = step.ends ? nil : await step.decoder.frame(step.next)
                do {
                    try await step.sleep(shownAt + step.delay - ContinuousClock.now)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                if step.wraps { completedPlays += 1 }
                if step.ends {
                    isPlaying = false
                    clock = nil
                    return
                }
                // A frame that can't be decoded keeps the one before it.
                if let decoded { frame = decoded }
                index = step.next
                shownAt = .now
            }
        })
    }

    /// Owns a clock's task and cancels it when let go, so a player that
    /// goes away takes its waiting frame and file with it.
    private final class Clock {
        let task: Task<Void, Never>
        init(_ task: Task<Void, Never>) { self.task = task }
        deinit { task.cancel() }
    }

    private struct Step {
        let next: Int
        /// Whether showing `next` starts another play.
        let wraps: Bool
        /// Whether this frame ends the last play, so nothing follows it.
        let ends: Bool
        let delay: Duration
        let decoder: AnimatedFrameDecoder
        let sleep: @Sendable (Duration) async throws -> Void
    }

    /// The frame after the one shown and how long to show this one. A play
    /// is counted only once the step completes.
    private func nextStep() -> Step {
        let wraps = index + 1 == image.frameCount
        let ends = wraps && image.plays > 0 && completedPlays + 1 >= image.plays
        return Step(next: wraps ? 0 : index + 1, wraps: wraps, ends: ends, delay: .seconds(image.delays[index]),
                    decoder: decoder, sleep: sleep)
    }
}

/// Decodes a player's frames off the main actor, one at a time.
actor AnimatedFrameDecoder {
    let image: AnimatedImage
    let maxPixel: Int

    init(image: AnimatedImage, maxPixel: Int) {
        self.image = image
        self.maxPixel = maxPixel
    }

    func frame(_ index: Int) -> CGImage? {
        Task.isCancelled ? nil : image.frame(index, maxPixel: maxPixel)
    }
}

/// "GIF", "APNG" or "WebP" on an animated image's tile, at its
/// bottom-leading corner. It's decoration: the tile's label names the file.
public struct AnimatedImageBadge: View {
    let format: AnimatedImage.Format
    let size: CGFloat

    /// - Parameter size: The label's point size: 10 on the Mac, 11 on iPhone.
    public init(_ format: AnimatedImage.Format, size: CGFloat) {
        self.format = format
        self.size = size
    }

    public var body: some View {
        Text(format.rawValue)
            .font(.system(size: size, weight: .semibold))
            .tracking(size * 0.04)
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: size <= 10 ? 3 : 4))
            .padding(6)
            .accessibilityHidden(true)
    }
}
