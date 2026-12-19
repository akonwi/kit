import AppKit
import ImageIO
import KitConversationUI
import Testing
import UniformTypeIdentifiers
@testable import Kit

/// Animated images: what ImageIO reads of a GIF or APNG, and how a player
/// steps through its frames.
@MainActor
struct AnimatedImageTests {
    @Test func readsAGIFsFramesDelaysAndPlays() throws {
        let image = try #require(AnimatedImage(data: AnimatedImageFixtures.gif))
        #expect(image.format == .gif)
        #expect(image.frameCount == 3)
        #expect(image.width == 2 && image.height == 1)
        // A delay of 0 shows for 100 ms, as browsers show it.
        #expect(image.delays == [0.05, 0.1, 0.2])
        // NETSCAPE's loop count of 2 repeats it twice after the first play.
        #expect(image.plays == 3)
    }

    @Test func compositesEachFrameAsItsDisposalSays() throws {
        let image = try #require(AnimatedImage(data: AnimatedImageFixtures.gif))
        // Frame 1 draws green over the right pixel and keeps frame 0's red;
        // frame 2 draws blue over the left one and keeps the green.
        #expect(AnimatedImageFixtures.pixels(try #require(image.frame(0, maxPixel: 2))) == [.red, .red])
        #expect(AnimatedImageFixtures.pixels(try #require(image.frame(1, maxPixel: 2))) == [.red, .green])
        #expect(AnimatedImageFixtures.pixels(try #require(image.frame(2, maxPixel: 2))) == [.blue, .green])
        #expect(image.frame(3, maxPixel: 2) == nil)
    }

    @Test func aGIFWithoutALoopCountPlaysOnceAndZeroPlaysForever() throws {
        #expect(try #require(AnimatedImage(data: AnimatedImageFixtures.gif(loop: nil))).plays == 1)
        #expect(try #require(AnimatedImage(data: AnimatedImageFixtures.gif(loop: 0))).plays == 0)
    }

    @Test func readsAnAPNG() throws {
        let image = try #require(AnimatedImage(data: AnimatedImageFixtures.apng(frames: 2, delay: 0.25)))
        #expect(image.format == .apng)
        #expect(image.format.typeIdentifier == UTType.png.identifier)
        #expect(image.frameCount == 2)
        #expect(image.delays == [0.25, 0.25])
        #expect(image.plays == 0)
    }

    @Test func aStillImageIsntAnimated() {
        #expect(AnimatedImage(data: AnimatedImageFixtures.apng(frames: 1, delay: 0.25)) == nil)
        #expect(AnimatedImage(data: Data("GIF89a".utf8)) == nil)
    }

    @Test func onlyTypesThatCanAnimateAreRead() {
        #expect(AnimatedImage.mayAnimate(mediaType: "image/gif", filename: "a.bin"))
        #expect(AnimatedImage.mayAnimate(mediaType: "Image/WebP; q=1", filename: "a"))
        #expect(AnimatedImage.mayAnimate(mediaType: "image/png", filename: "a.png"))
        #expect(!AnimatedImage.mayAnimate(mediaType: "image/jpeg", filename: "a.gif"))
        #expect(AnimatedImage.mayAnimate(mediaType: nil, filename: "build.GIF"))
        #expect(!AnimatedImage.mayAnimate(mediaType: nil, filename: "photo.jpg"))
    }

    @Test func framesStayWithinTheirPixelBudget() throws {
        let image = try #require(AnimatedImage(data: AnimatedImageFixtures.gif))
        #expect(image.frameSide(within: 4096) == 2)
        #expect(image.frameSide(within: 1) == 1)
    }

    @Test func unreadableOrHugeDelaysStayWithinBounds() {
        #expect(AnimatedImage.delay(unclamped: .nan, clamped: 0.5) == 0.1)
        #expect(AnimatedImage.delay(unclamped: .infinity, clamped: nil) == 0.1)
        #expect(AnimatedImage.delay(unclamped: -1, clamped: nil) == 0.1)
        #expect(AnimatedImage.delay(unclamped: nil, clamped: 0.01) == 0.1)
        #expect(AnimatedImage.delay(unclamped: 1e300, clamped: nil) == AnimatedImage.maximumDelay)
        #expect(AnimatedImage.delay(unclamped: nil, clamped: 0.02) == 0.02)
    }

    @Test func playsEachFrameForItsDelayAsManyTimesAsTheFileSays() async throws {
        let image = try #require(AnimatedImage(data: AnimatedImageFixtures.gif))
        let clock = FrameClock()
        let player = AnimatedImagePlayer(image: image, maxPixel: 2, playing: true, sleep: clock.sleep)
        await player.prepare()
        #expect(player.frame != nil && player.index == 0)
        player.isActive = true
        let shown = await clock.play(player)
        #expect(shown == [0, 1, 2, 0, 1, 2, 0, 1, 2])
        // Every frame waits its delay, the last play's last frame too, less
        // what decoding the next one took.
        #expect(clock.waits.count == 9)
        #expect(zip(clock.waits, [50, 100, 200, 50, 100, 200, 50, 100, 200]).allSatisfy { $0 <= .milliseconds($1) })
        #expect(player.finished && !player.isPlaying && player.index == 2)

        // Play after the last play starts over from the first frame.
        player.play()
        await clock.next { player.index == 1 }
        #expect(player.isPlaying)
        player.isActive = false
    }

    @Test func pausingOnALastFrameKeepsItsPlay() async throws {
        let image = try #require(AnimatedImage(data: AnimatedImageFixtures.gif))
        let clock = FrameClock()
        let player = AnimatedImagePlayer(image: image, maxPixel: 2, playing: true, sleep: clock.sleep)
        player.isActive = true
        await clock.next { player.index == 1 }
        await clock.next { player.index == 2 }
        await clock.until { clock.pending == 1 }
        // Paused while the first play's last frame waits, and again once
        // resumed, the animation still plays three times through.
        player.pause()
        await clock.until { clock.pending == 0 }
        player.play()
        await clock.until { clock.pending == 1 }
        player.isActive = false
        await clock.until { clock.pending == 0 }
        player.isActive = true
        let shown = await clock.play(player)
        #expect(shown == [2, 0, 1, 2, 0, 1, 2])
        #expect(player.finished)
    }

    @Test func advancesOnlyWhileActiveAndPlaying() async throws {
        let image = try #require(AnimatedImage(data: AnimatedImageFixtures.gif(loop: 0)))
        let clock = FrameClock()
        let player = AnimatedImagePlayer(image: image, maxPixel: 2, playing: true, sleep: clock.sleep)
        await clock.settle()
        #expect(clock.waits.isEmpty && player.index == 0)

        player.isActive = true
        await clock.next { player.index == 1 }

        player.pause()
        await clock.until { clock.pending == 0 }
        await clock.settle()
        #expect(!player.isPlaying && player.index == 1 && clock.pending == 0)

        player.play()
        await clock.next { player.index == 2 }

        player.isActive = false
        await clock.until { clock.pending == 0 }
        await clock.settle()
        #expect(player.isPlaying && player.index == 2 && clock.pending == 0)
    }

    @Test func reduceMotionsPlayerHoldsItsFirstFrameUntilPlay() async throws {
        let image = try #require(AnimatedImage(data: AnimatedImageFixtures.gif(loop: 0)))
        let clock = FrameClock()
        let first = try #require(image.frame(0, maxPixel: 2))
        let player = AnimatedImagePlayer(image: image, maxPixel: 2, playing: false, first: first, sleep: clock.sleep)
        player.isActive = true
        await clock.settle()
        #expect(player.frame === first && player.index == 0 && clock.waits.isEmpty)
        player.toggle()
        await clock.next { player.index == 1 }
        #expect(player.isPlaying)
        player.isActive = false
    }

    @Test func aPlayerLetGoStopsItsClock() async throws {
        let image = try #require(AnimatedImage(data: AnimatedImageFixtures.gif(loop: 0)))
        let clock = FrameClock()
        weak var released: AnimatedImagePlayer?
        do {
            let player = AnimatedImagePlayer(image: image, maxPixel: 2, playing: true, sleep: clock.sleep)
            player.isActive = true
            // Once the second frame waits on its delay.
            await clock.next { player.index == 1 && clock.pending == 1 }
            released = player
        }
        // Letting the player go cancels the frame its clock was waiting on.
        #expect(released == nil)
        await clock.until { clock.pending == 0 }
        await clock.settle()
        #expect(clock.waits.count == 2 && clock.pending == 0)
    }

    @Test func aLoadedGIFKeepsItsAnimation() throws {
        let loaded = try #require(LoadedImage(data: AnimatedImageFixtures.gif))
        #expect(loaded.animation?.frameCount == 3)
        #expect(AnimatedImageFixtures.pixels(loaded.cgImage) == [.red, .red])
        #expect(try #require(LoadedImage(data: AnimatedImageFixtures.apng(frames: 1, delay: 0.1))).animation == nil)
    }

    @Test func copyingAnAnimatedImageKeepsItsFileBesideAStillPicture() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let data = AnimatedImageFixtures.gif
        let loaded = try #require(LoadedImage(data: data))
        ImagePasteboard.write(NSImage(cgImage: loaded.cgImage, size: .zero), file: data, animation: loaded.animation, to: pasteboard)
        #expect(pasteboard.data(forType: NSPasteboard.PasteboardType(UTType.gif.identifier)) == data)
        #expect(pasteboard.data(forType: .tiff) != nil)

        let still = try #require(LoadedImage(data: AnimatedImageFixtures.apng(frames: 1, delay: 0.1)))
        ImagePasteboard.write(NSImage(cgImage: still.cgImage, size: .zero), file: still.data, animation: nil, to: pasteboard)
        #expect(pasteboard.data(forType: NSPasteboard.PasteboardType(UTType.gif.identifier)) == nil)
        #expect(pasteboard.canReadObject(forClasses: [NSImage.self]))
    }
}

/// Stands in for a frame's wait: each `next` ends one wait, and records
/// how long each was.
@MainActor final class FrameClock {
    private(set) var waits: [Duration] = []
    private var waiting: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
    private var issued = 0
    var pending: Int { waiting.count }

    nonisolated var sleep: @Sendable (Duration) async throws -> Void {
        { [weak self] duration in
            guard let self else { throw CancellationError() }
            try await self.wait(duration)
        }
    }

    private func wait(_ duration: Duration) async throws {
        issued += 1
        let id = issued
        waits.append(duration)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                register(id, continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
    }

    private func register(_ id: Int, _ continuation: CheckedContinuation<Void, any Error>) {
        if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { waiting.append((id, continuation)) }
    }

    /// Cancels only the wait that was cancelled, never a newer clock's.
    private func cancel(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// Waits for `done`, recording a failure if it never holds.
    func until(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<10_000 where !done() { await Task.yield() }
        #expect(done(), sourceLocation: sourceLocation)
    }

    /// Ends the wait the player starts next, then waits for `done`.
    func next(sourceLocation: SourceLocation = #_sourceLocation, until done: () -> Bool) async {
        await until({ !waiting.isEmpty }, sourceLocation: sourceLocation)
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().continuation.resume()
        await until(done, sourceLocation: sourceLocation)
    }

    /// Ends each wait in turn until the player stops, and returns the
    /// frames it showed, from the one it shows now.
    func play(_ player: AnimatedImagePlayer, sourceLocation: SourceLocation = #_sourceLocation) async -> [Int] {
        var shown = [player.index]
        for _ in 0..<100 where player.isPlaying {
            await next(sourceLocation: sourceLocation) { !waiting.isEmpty || !player.isPlaying }
            if shown.last != player.index { shown.append(player.index) }
        }
        return shown
    }

    /// Lets anything the player would do without a wait ending happen.
    func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }
}

enum AnimatedImageFixtures {
    enum Pixel: Equatable { case red, green, blue, other }

    /// A 2 × 1 GIF: red, then green over the right pixel kept over red,
    /// then blue over the left; delays of 50 ms, 0 and 200 ms; NETSCAPE's
    /// loop count 2.
    static let gif = gif(loop: 2)

    static func gif(loop: UInt8?) -> Data {
        var bytes: [UInt8] = Array("GIF89a".utf8) + [2, 0, 1, 0, 0xF1, 0, 0] + [255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0]
        if let loop { bytes += [0x21, 0xFF, 0x0B] + Array("NETSCAPE2.0".utf8) + [3, 1, loop, 0, 0] }
        bytes += frame(x: 0, width: 2, pixels: [0, 0], disposal: 1, delay: 5)
        bytes += frame(x: 1, width: 1, pixels: [1], disposal: 1, delay: 0)
        bytes += frame(x: 0, width: 1, pixels: [2], disposal: 2, delay: 20)
        return Data(bytes + [0x3B])
    }

    private static func frame(x: UInt8, width: UInt8, pixels: [UInt8], disposal: UInt8, delay: UInt8) -> [UInt8] {
        [0x21, 0xF9, 4, disposal << 2, delay, 0, 0, 0] + [0x2C, x, 0, 0, 0, width, 0, 1, 0, 0] + lzw(pixels)
    }

    /// Uncompressed LZW at 3 bits a code: a clear code before each index,
    /// so the code table never grows.
    private static func lzw(_ indices: [UInt8]) -> [UInt8] {
        var bits: [Bool] = []
        func emit(_ code: Int) { for bit in 0..<3 { bits.append((code >> bit) & 1 == 1) } }
        emit(4)
        for index in indices { emit(Int(index)); emit(4) }
        emit(5)
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        for (offset, bit) in bits.enumerated() {
            if bit { byte |= 1 << (offset % 8) }
            if offset % 8 == 7 { bytes.append(byte); byte = 0 }
        }
        if bits.count % 8 != 0 { bytes.append(byte) }
        return [2, UInt8(bytes.count)] + bytes + [0]
    }

    /// A 4 × 2 PNG of `frames` solid frames, animated when there are several.
    static func apng(frames: Int, delay: Double) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, frames, nil)!
        if frames > 1 {
            CGImageDestinationSetProperties(destination, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: 0]] as CFDictionary)
        }
        for index in 0..<frames {
            let context = CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(index.isMultiple(of: 2) ? CGColor(red: 1, green: 0, blue: 0, alpha: 1) : CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
            CGImageDestinationAddImage(destination, context.makeImage()!,
                                       frames > 1 ? [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: delay]] as CFDictionary : nil)
        }
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// The first row's pixels, by colour.
    static func pixels(_ image: CGImage) -> [Pixel] {
        let width = image.width
        let context = CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: 1))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        return (0..<width).map { column in
            switch (bytes[column * 4], bytes[column * 4 + 1], bytes[column * 4 + 2]) {
            case (250..., ...5, ...5): .red
            case (...5, 250..., ...5): .green
            case (...5, ...5, 250...): .blue
            default: .other
            }
        }
    }
}
