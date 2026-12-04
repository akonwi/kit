import AppKit
import Testing
@testable import Kit

@MainActor struct BrowserScreenshotTests {
    private func engine() -> FakeBrowserEngine {
        let engine = FakeBrowserEngine()
        engine.view.frame.size = CGSize(width: 120, height: 80)
        engine.pageImage = CGContext(data: nil, width: 240, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        return engine
    }

    @Test func reverseDragAndClipToFractionalViewport() {
        let region = BrowserScreenshotSession.region(from: CGPoint(x: 111, y: 100), to: CGPoint(x: -3.5, y: 12.5))
        #expect(region == CGRect(x: -3.5, y: 12.5, width: 114.5, height: 87.5))
        let viewport = CGSize(width: 90.5, height: 80.25)
        #expect(BrowserScreenshotSession.captureRect(region, viewport: viewport) == CGRect(x: 0, y: 12, width: 90.5, height: 68.25))
        #expect(BrowserScreenshotSession.captureRect(CGRect(x: 110, y: 0, width: 10, height: 10), viewport: viewport) == nil)
    }

    @Test func captureViewportAndFollowUp() async throws {
        let engine = engine()
        let session = BrowserScreenshotSession(engine: engine)
        #expect(session.state == .picking)
        #expect(session.state.instruction == "Click element · Drag region")
        await session.capture(.viewport)
        #expect(engine.imagedRects == [CGRect(x: 0, y: 0, width: 120, height: 80)])
        #expect(session.state == .finished)
        #expect(session.feedback == .none)
        let shot = try #require(session.screenshot)
        #expect(shot.filename.hasPrefix("Screenshot "))
        #expect(shot.filename.hasSuffix(".png"))
        #expect(shot.image.width == 240)
        #expect(Array(shot.png.prefix(8)) == [137, 80, 78, 71, 13, 10, 26, 10])

        session.copy { data in
            #expect(data == shot.png)
            return false
        }
        #expect(session.feedback.text == "Couldn’t copy the screenshot.")
        session.copy { $0 == shot.png }
        #expect(session.feedback == .none)

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        await session.save { try $0.save(in: folder) }
        let first = try #require(session.savedFile)
        #expect(first.lastPathComponent == shot.filename)
        #expect(try Data(contentsOf: first) == shot.png)
        await session.save { try $0.save(in: folder) }
        let second = try #require(session.savedFile)
        #expect(second.lastPathComponent == String(shot.filename.dropLast(4)) + " 2.png")
        #expect(try Data(contentsOf: second) == shot.png)
        #expect(session.feedback.text == "Saved to Downloads")

        session.add { _ in "Connect to add to message." }
        #expect(session.feedback.text == "Connect to add to message.")
        session.add { capture in
            #expect(capture.png == shot.png)
            return nil
        }
        #expect(session.feedback.text == "Added to message")
        #expect(session.added)
    }

    @Test func cropPickedElementAndRetainSelectionModeOnFailure() async {
        let engine = engine()
        let session = BrowserScreenshotSession(engine: engine)
        await session.capture(.region(CGRect(x: 0, y: 0, width: 0.25, height: 0.25)))
        #expect(session.state == .failed("Couldn’t capture that area. Try again."))
        await session.capture(.element(CGPoint(x: 6, y: 30), deep: true))
        #expect(session.state == .failed("Couldn’t select an element. Try again."))
        engine.annotationResults["hover"] = #"{"hovered":{"label":"article","rect":{"x":-5,"y":15,"width":25,"height":10}},"viewport":{"width":60,"height":40}}"#
        session.picker.viewSize = engine.view.bounds.size
        await session.capture(.element(CGPoint(x: 6, y: 30), deep: true))
        #expect(session.state == .finished)
        #expect(engine.imagedRects == [CGRect(x: 0, y: 30, width: 40, height: 20)])
        #expect(engine.annotationScripts.first?.arguments["deep"] as? Bool == true)
    }

    @Test func captureHandsOffTheResultAndNavigationCancelsTheNextPick() async throws {
        let engine = engine()
        let tab = BrowserTab(url: URL(string: "https://example.com")) { engine }
        tab.startScreenshot()
        let result = try #require(await tab.captureScreenshot(.viewport))
        #expect(result.screenshot != nil)
        #expect(tab.screenshot == nil)
        tab.startScreenshot()
        engine.change { $0.loading = true }
        #expect(tab.screenshot == nil)
        #expect(await tab.captureScreenshot(.viewport) == nil)
    }
}
