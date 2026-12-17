import AppKit
import SwiftUI
import Testing
@testable import Kit

/// The outline a session tab shows while its session opens.
@MainActor
struct SessionSkeletonTests {
    private func host<Content: View>(_ view: Content) -> (NSWindow, NSView) {
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 700))
        let host = NSHostingView(rootView: view.frame(width: 900, height: 700))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    @Test func withReducedMotionAPlaceholderStaysStill() {
        let (window, host) = host(SkeletonPlaceholder(color: .gray, cornerRadius: 4, pulses: false))
        defer { window.close() }
        let layers = [host].flatMap { [$0] + $0.subviews.flatMap { [$0] + $0.subviews } }.compactMap(\.layer)
        let colored = layers.filter { $0.backgroundColor == NSColor.gray.cgColor }
        #expect(colored.count == 1)
        #expect(colored.first?.animation(forKey: SkeletonPlaceholder.animationKey) == nil)
        #expect(colored.first?.opacity == 1)
    }
}
