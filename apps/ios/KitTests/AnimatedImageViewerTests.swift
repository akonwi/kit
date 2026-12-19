import ImageIO
import KitConversationUI
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Kit

/// Animated images in the full-screen viewer.
@MainActor
struct AnimatedImageViewerTests {
    /// The viewer plays an animated image from the frame it decoded, keeps
    /// a still one still, and lets its player go when it closes.
    @Test func theViewerPlaysAnAnimatedImage() async throws {
        let loader = FixtureGalleryImages([("a", CGSize(width: 32, height: 16), .black), ("s", CGSize(width: 32, height: 16), .black)])
        loader.files["a"] = Self.apng(frames: 3)
        let images = [GalleryImage(id: "a", filename: "a.png"), GalleryImage(id: "s", filename: "s.png")]
        let pages = ViewerPages(images: images, loader: loader)
        pages.keep(around: 0)
        try await ImageGalleryTests.wait { pages.picture(images[0]).image != nil && pages.picture(images[1]).image != nil }

        let player = try #require(pages.picture(images[0]).player)
        #expect(player.isPlaying)
        #expect(player.image.format == .apng && player.image.frameCount == 3)
        #expect(player.frame?.width == 4 && player.index == 0)
        #expect(pages.picture(images[1]).player == nil)

        pages.pauseAnimations()
        #expect(!player.isPlaying)
        pages.stop()
        #expect(pages.picture(images[0]).player == nil && !player.isActive)
    }

    /// With Reduce Motion on, an animated image opens paused.
    @Test func reduceMotionOpensAnAnimatedImagePaused() async throws {
        let loader = FixtureGalleryImages([("a", CGSize(width: 32, height: 16), .black)])
        loader.files["a"] = Self.apng(frames: 2)
        let images = [GalleryImage(id: "a", filename: "a.png")]
        let pages = ViewerPages(images: images, loader: loader)
        pages.reducesMotion = true
        pages.keep(around: 0)
        try await ImageGalleryTests.wait { pages.picture(images[0]).image != nil }
        let player = try #require(pages.picture(images[0]).player)
        #expect(!player.isPlaying && player.index == 0)
    }

    /// A tile reads an image's file for its animation only when its type can animate.
    @Test func onlyImagesThatCanAnimateAreReadForIt() async throws {
        let loader = FixtureGalleryImages([("a", CGSize(width: 32, height: 16), .black), ("j", CGSize(width: 32, height: 16), .black)])
        loader.files["a"] = Self.apng(frames: 2)
        #expect(try await loader.animation(GalleryImage(id: "a", filename: "a.png"))?.frameCount == 2)
        #expect(try await loader.animation(GalleryImage(id: "j", filename: "j.jpg", mediaType: "image/jpeg")) == nil)
        #expect(loader.dataRequests == ["a": 1])
    }

    /// A 4 × 2 PNG of `frames` solid frames, 100 ms each, looping forever.
    static func apng(frames: Int) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, frames, nil)!
        CGImageDestinationSetProperties(destination, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: 0]] as CFDictionary)
        for index in 0..<frames {
            let color = index.isMultiple(of: 2) ? UIColor.red : UIColor.blue
            CGImageDestinationAddImage(destination, FixtureGalleryImages.solid(color, size: CGSize(width: 4, height: 2)),
                                       [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 0.1]] as CFDictionary)
        }
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
