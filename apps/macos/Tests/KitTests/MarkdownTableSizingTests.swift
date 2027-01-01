import AppKit
import SwiftUI
import Testing
@testable import Kit

@MainActor struct MarkdownTableLayoutTests {
    static let table = """
    | Topic | `v1.md` / `protocol.schema.json` | Kit |
    | --- | --- | --- |
    | `kit/session/submit-message` params | `sessionId` required; no `idempotencyKey` | rejects `sessionId`; accepts `idempotencyKey` (ADR 0041) |
    | `kit/system/open-url` | platform opener | asks the session's attached clients (ADR 0049); rate limit `-32006` `rate_limited` |
    | Web mode (`ui.toast.requested`, `activate_chrome_contribution`) | specified | Kit has no web mode; plugins see none of this |
    """

    /// A lazy stack measures rows that are off screen outside the scroll
    /// view that will hold them; a table measured that way must be as tall
    /// as it is on screen, or rows shift as they come into view.
    @Test func aTableMeasuresTheSameWhereverItIsHosted() {
        let theme = ThemeConfiguration.decode("").theme(dark: true)
        func height(window width: CGFloat?) -> CGFloat {
            let host = NSHostingView(rootView: MarkdownView(source: Self.table).environment(\.mica, theme)
                .frame(width: 600).fixedSize(horizontal: false, vertical: true))
            guard let width else { return host.fittingSize.height }
            let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: width, height: 900))
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let unhosted = height(window: nil)
        #expect(height(window: 600) == unhosted)
        #expect(height(window: 1550) == unhosted)
    }
}
