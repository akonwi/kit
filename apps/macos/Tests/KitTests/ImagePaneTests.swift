import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Kit

/// Opening transcript images in the viewer, and its zoom.
@MainActor
struct ImagePaneTests {
    private let image = WorkspacePane.image(id: "att_1", filename: "screen: shot.png")

    private func tabs(_ workspace: WorkspaceState) -> TileArrangement.Node { workspace.arrangement.root }

    @Test func imagePanesKeepTheirFilenameThroughRestoration() {
        #expect(image.id == "image:att_1:screen: shot.png")
        #expect(image.title == "screen: shot.png")
        #expect(WorkspacePane(id: image.id) == image)
        #expect(WorkspacePane(id: "image:att_1") == nil)
        #expect(WorkspacePane(id: "image::shot.png") == nil)
        #expect(WorkspacePane(id: "image:att_1:") == nil)
    }

    @Test func opensInANewTileRightOfTheTranscript() {
        let workspace = WorkspaceState()
        workspace.open(image, beside: .conversation)
        #expect(tabs(workspace) == .split(.init(axis: .horizontal, ratio: 0.5,
            first: .tile(.init(panes: ["conversation"], selected: "conversation")),
            second: .tile(.init(panes: [image.id], selected: image.id)))))
        #expect(workspace.selected == image)
    }

    @Test func joinsTheTileBesideTheTranscriptAndReselectsAnOpenImage() {
        let workspace = WorkspaceState()
        workspace.open(.review)
        workspace.split(.review, .right)
        workspace.open(.scratchpad)
        workspace.focus(tile: workspace.tile(containing: .conversation)!)
        workspace.open(image, beside: .conversation)
        let second = WorkspacePane.image(id: "att_2", filename: "b.png")
        workspace.open(second, beside: .conversation)
        #expect(tabs(workspace) == .split(.init(axis: .horizontal, ratio: 0.5,
            first: .tile(.init(panes: ["conversation"], selected: "conversation")),
            second: .tile(.init(panes: ["review", "scratchpad", image.id, second.id], selected: second.id)))))

        workspace.open(image, beside: .conversation)
        #expect(workspace.selected == image)
        #expect(workspace.panes.filter { $0 == image }.count == 1)
    }

    @Test func zoomStepsThroughPreviewsScalesWithinRange() {
        let zoom = ImageZoom()
        #expect(zoom.fitted)
        zoom.scale = 0.42
        zoom.zoomIn()
        #expect(!zoom.fitted)
        #expect(zoom.scale == 0.5)
        zoom.zoomOut(); zoom.zoomOut()
        #expect(zoom.scale == 0.25)
        zoom.actualSize()
        #expect(zoom.scale == 1)
        zoom.scale = 16
        zoom.zoomIn()
        #expect(zoom.scale == 16)
        zoom.fit()
        #expect(zoom.fitted)
    }

    @Test func wheelZoomKeepsThePointUnderThePointerAndUpdatesFit() throws {
        let scroll = wheelCanvas()
        let zoom = ImageZoom()
        let coordinator = ImageCanvas.Coordinator(zoom: zoom)
        coordinator.scroll = scroll
        scroll.onWheelZoom = coordinator.magnified
        scroll.contentView.scroll(to: CGPoint(x: 300, y: 400))
        let pointer = CGPoint(x: 160, y: 130)
        let document = try #require(scroll.documentView)
        let anchor = document.convert(pointer, from: nil)

        #expect(scroll.zoomForWheel(vertical: 1, at: pointer))
        #expect(abs(scroll.magnification - 1.2) < 0.001)
        #expect(!zoom.fitted)
        #expect(zoom.scale == scroll.magnification)
        #expect(zoom.request == 0) // No command to reapply the zoom around the pane center.
        let anchored = document.convert(anchor, to: nil)
        #expect(abs(anchored.x - pointer.x) < 1)
        #expect(abs(anchored.y - pointer.y) < 1)

        #expect(scroll.zoomForWheel(vertical: -1, at: pointer))
        #expect(abs(scroll.magnification - 1) < 0.001)
        #expect(scroll.zoomForWheel(vertical: -1, inverted: true, at: pointer))
        #expect(abs(scroll.magnification - 1.2) < 0.001)
    }

    @Test func wheelZoomClampsAndDoesNotPanAtEitherLimit() {
        let scroll = wheelCanvas()
        var changes = 0
        scroll.onWheelZoom = { changes += 1 }
        for (start, direction, limit) in [(CGFloat(15), CGFloat(1), scroll.maxMagnification),
                                           (0.055, -1, scroll.minMagnification)] {
            scroll.magnification = start
            #expect(scroll.zoomForWheel(vertical: direction, at: .zero))
            #expect(scroll.magnification == limit)
            let bounds = scroll.contentView.bounds
            #expect(scroll.zoomForWheel(vertical: direction, at: .zero))
            #expect(scroll.contentView.bounds == bounds)
        }
        #expect(changes == 2)
    }

    @Test func wheelZoomDeclinesInputThatShouldPan() {
        let scroll = wheelCanvas()
        #expect(!scroll.zoomForWheel(vertical: 1, at: .zero))
        scroll.onWheelZoom = { Issue.record("Unexpected wheel zoom") }
        #expect(!scroll.zoomForWheel(vertical: 1, precise: true, at: .zero))
        #expect(!scroll.zoomForWheel(vertical: 1, phase: .changed, at: .zero))
        #expect(!scroll.zoomForWheel(vertical: 0, horizontal: 1, at: .zero))
        #expect(!scroll.zoomForWheel(vertical: 0, at: .zero))
        #expect(!scroll.zoomForWheel(vertical: 1, shifted: true, at: .zero))
        scroll.onWheelZoom = nil
        #expect(!scroll.zoomForWheel(vertical: 1, at: .zero))
        #expect(scroll.magnification == 1)
    }

    @Test func inlineCanvasPassesWheelScrollAlongWithoutMovingItsDocument() throws {
        let scroll = ImageScrollView(size: CGSize(width: 800, height: 800), inline: true)
        let parent = ScrollReceiver(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        parent.addSubview(scroll)
        scroll.frame = parent.bounds
        scroll.magnification = 2
        let before = scroll.documentVisibleRect
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: -3, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
        scroll.scrollWheel(with: event)
        #expect(parent.received == 1)
        #expect(scroll.documentVisibleRect == before)
        #expect(scroll.magnification == 2)
    }

    private final class ScrollReceiver: NSView {
        var received = 0
        override func scrollWheel(with event: NSEvent) { received += 1 }
    }

    private func wheelCanvas() -> ImageScrollView {
        let scroll = ImageScrollView(size: CGSize(width: 2_000, height: 2_000))
        scroll.frame = CGRect(x: 30, y: 20, width: 400, height: 300)
        return scroll
    }

    @Test func decodesThePixelSizeAndRejectsData() throws {
        let context = try #require(CGContext(data: nil, width: 30, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        let loaded = try #require(LoadedImage(data: data as Data))
        #expect(loaded.width == 30 && loaded.height == 20)
        #expect(loaded.cgImage.width == 30)
        #expect(LoadedImage(data: Data("not an image".utf8)) == nil)
    }
}
