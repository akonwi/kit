import AppKit
import SwiftUI
import Testing
@testable import Kit

/// A fenced block's header: its label, and a Copy button that keeps its
/// place but shows nothing until the pointer or keyboard focus reaches it.
@MainActor struct FenceCardTests {
    static let width: CGFloat = 400
    static let source = "let answer = 42\n"
    /// The header is as tall as the button, which ends 2 points from the
    /// card's edge.
    static let headerHeight: CGFloat = 44
    static let button: ClosedRange<CGFloat> = 354...398

    /// A card in a window of its own, copying to a private pasteboard.
    @MainActor struct Card {
        let window: NSWindow
        let host: NSView
        let pasteboard: NSPasteboard
        let theme: MicaTheme

        init(theme: MicaTheme = MicaTheme(dark: false)) {
            let pasteboard = NSPasteboard(name: .init("kit-fence-card-\(UUID().uuidString)"))
            let host = NSHostingView(rootView: FenceCard(label: "Swift", copy: FenceCardTests.source, pasteboard: pasteboard) {
                Text(FenceCardTests.source).padding(14)
            }
            .frame(width: FenceCardTests.width).frame(maxHeight: .infinity, alignment: .top).environment(\.mica, theme).background(theme.surface))
            let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: FenceCardTests.width, height: 100))
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            self.window = window
            self.host = host
            self.pasteboard = pasteboard
            self.theme = theme
        }

        /// Clicks `point`, in points from the card's top-leading corner, and
        /// reports whether it copied.
        func click(_ point: CGPoint) throws -> Bool {
            let before = pasteboard.changeCount
            let location = host.convert(NSPoint(x: point.x, y: point.y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
            return pasteboard.changeCount != before
        }

        /// Whether anything is drawn in the header between two points from
        /// the leading edge.
        func draws(_ columns: ClosedRange<CGFloat>) throws -> Bool {
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            func color(_ x: CGFloat, _ y: CGFloat) -> NSColor? {
                bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)
            }
            // The card's fill, between the label and the button.
            let fill = try #require(color(FenceCardTests.width / 2, FenceCardTests.headerHeight / 2))
            return stride(from: columns.lowerBound, to: columns.upperBound, by: 0.5).contains { x in
                stride(from: 14, to: FenceCardTests.headerHeight - 14, by: 0.5).contains { y in
                    guard let drawn = color(x, y) else { return false }
                    return abs(drawn.redComponent - fill.redComponent) > 0.06
                }
            }
        }
    }

    @Test func copyIsHiddenUntilItsReached() async throws {
        let card = Card()
        defer { card.window.close() }
        try await eventually { (try? card.draws(14...60)) == true }
        #expect(try !card.draws(Self.button))
    }

    /// Anywhere in its 44 points copies the source, and nowhere else does.
    @Test func theButtonFillsTheHeadersEnd() async throws {
        let card = Card()
        defer { card.window.close() }
        try await eventually { (try? card.draws(14...60)) == true }
        #expect(try card.click(CGPoint(x: 376, y: 22)))
        #expect(card.pasteboard.string(forType: .string) == Self.source)
        for x in [355, 397] { #expect(try card.click(CGPoint(x: x, y: 22)), "\(x) across") }
        for y in [1, 43] { #expect(try card.click(CGPoint(x: 376, y: y)), "\(y) down") }
        #expect(try !card.click(CGPoint(x: 352, y: 22)))
        #expect(try !card.click(CGPoint(x: 376, y: 46)))
    }
}
