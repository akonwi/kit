import AppKit
import KitPresentation
import KitTranscript
import SwiftUI
import Testing
@testable import Kit

/// A click on a link in rendered Markdown opens it with the environment's
/// `openURL`, as the link's menu does: a file link in its tab, a session
/// mention in its session, a web link in a browser tab, and a ⌘-clicked
/// file on this Mac in its default app. The field follows the link itself,
/// so AppKit never hands a `kit-file:` link to the system.
@MainActor struct MarkdownLinkClickTests {
    static let source = "Read [the docs](https://example.com/guide) or [the notes](/srv/notes.md) before you start. Ask #[session:ses_release]."

    /// The rendered Markdown of a transcript, opening its links in
    /// `workspace` beside the conversation, and what they opened outside it.
    @MainActor struct Clicks {
        let rendered: TranscriptHoverTests.Rendered
        let workspace = WorkspaceState()
        let engines = FakeBrowserEngines()
        let opened = ThisMacGateTests.Opened()
        let sessions = Sessions()

        @MainActor final class Sessions { var opened: [String] = [] }

        init(openURL: ((WorkspaceState, TranscriptSessionLink) -> OpenURLAction)? = nil) {
            _ = NSApplication.shared
            let sessions = sessions
            let sessionLink = TranscriptSessionLink(serverID: "local", title: { $0 == "ses_release" ? "Release notes" : nil }) { id in
                MainActor.assumeIsolated { sessions.opened.append(id) }
            }
            workspace.makeBrowserEngine = engines.make
            workspace.currentDirectory = { "/work" }
            workspace.thisMac = { .available }
            workspace.localFiles = opened.opener(apps: [], default: "TextEdit")
            let action = openURL?(workspace, sessionLink)
                ?? .transcript(workspace, beside: .conversation, sessionLink: sessionLink)
            rendered = TranscriptHoverTests.Rendered(MarkdownLinkClickTests.source, message: true,
                                                     sessionLink: sessionLink, openURL: action)
            rendered.hover.linkActions = .transcript(workspace, beside: .conversation, sessionLink: sessionLink)
        }

        func close() {
            _ = TextLinkHover.takeCommandClick(for: URL(string: "https://example.com/guide")!)
            Self.forgetModifiers()
            rendered.close()
        }

        /// Makes a plain event the app's current event. A click's dequeued
        /// release stays `NSApp.currentEvent` after the test, and a ⌘-click's
        /// would make a later test's link open as ⌘-clicked.
        static func forgetModifiers() {
            guard let plain = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)
            else { return }
            NSApp.postEvent(plain, atStart: true)
            _ = NSApp.nextEvent(matching: .applicationDefined, until: .distantPast, inMode: .default, dequeue: true)
        }

        /// Clicks the middle of `text`'s first line as a person does: the
        /// press, then the release that follows the link.
        func click(_ text: String, modifiers: NSEvent.ModifierFlags = []) throws {
            let rect = try #require(try rendered.editorRects(rendered.range(of: text)).first)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: rect.midX, y: rect.midY), modifierFlags: modifiers,
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: rendered.window.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1))
            }
            let down = try event(.leftMouseDown), up = try event(.leftMouseUp)
            // The region notes a ⌘-click as the app's monitor would.
            _ = rendered.hover.intercept(down)
            // The text may track the press to its release, or follow the
            // link when the release arrives; queued, the release serves either.
            NSApp.postEvent(up, atStart: true)
            NSApp.sendEvent(down)
            if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
                NSApp.sendEvent(release)
            }
        }
    }

    @Test func aClickedFileLinkOpensItsTabInKit() throws {
        let clicks = Clicks()
        defer { clicks.close() }
        try clicks.click("the notes")
        #expect(clicks.workspace.panes == [.conversation, .hostFile("/srv/notes.md")])
        #expect(clicks.opened.opened == [])
    }

    @Test func aCommandClickedFileLinkOnThisMacOpensInItsDefaultApp() throws {
        let clicks = Clicks()
        defer { clicks.close() }
        try clicks.click("the notes", modifiers: .command)
        #expect(clicks.opened.opened == [URL(fileURLWithPath: "/srv/notes.md")])
        #expect(clicks.workspace.panes == [.conversation])
        Clicks.forgetModifiers()
        #expect(NSApp.currentEvent?.type == .applicationDefined)
        #expect(NSApp.currentEvent?.modifierFlags == [])
    }

    @Test func aClickedWebLinkOpensInABrowserTab() throws {
        let clicks = Clicks()
        defer { clicks.close() }
        try clicks.click("the docs")
        #expect(clicks.workspace.panes.last.flatMap(clicks.workspace.browser)?.url == URL(string: "https://example.com/guide"))
    }

    @Test func aClickedSessionMentionOpensItsSessionHoweverItsClicked() throws {
        let clicks = Clicks()
        defer { clicks.close() }
        try clicks.click("#Release notes")
        try clicks.click("#Release notes", modifiers: .command)
        #expect(clicks.sessions.opened == ["ses_release", "ses_release"])
        #expect(clicks.workspace.panes == [.conversation])
    }

    /// The link reaches the environment's `openURL` while the click says
    /// whether ⌘ was held, so a ⌘-clicked web link opens in the default
    /// browser and a plain one in Kit.
    @Test func aClickedLinkGoesToTheEnvironmentsOpenURLWithItsCommandKey() throws {
        final class Opened { var links: [(URL, Bool)] = [] }
        let opened = Opened()
        let clicks = Clicks { _, _ in
            OpenURLAction { url in
                opened.links.append((url, OpenURLAction.clickedExternally(url)))
                return .handled
            }
        }
        defer { clicks.close() }
        let guide = try #require(URL(string: "https://example.com/guide"))
        let notes = try #require(FilePaths.link("/srv/notes.md"))
        try clicks.click("the docs")
        try clicks.click("the docs", modifiers: .command)
        try clicks.click("the notes")
        #expect(opened.links.map(\.0) == [guide, guide, notes])
        #expect(opened.links.map(\.1) == [false, true, false])
    }

    /// The field tells its editor it followed the link, so the editor
    /// doesn't open it with the system's handler; without an `openURL` it
    /// leaves the link to AppKit.
    @Test func theFieldFollowsItsLinksInPlaceOfTheSystem() throws {
        final class Opened { var urls: [URL] = [] }
        let opened = Opened()
        let clicks = Clicks { _, _ in OpenURLAction { opened.urls.append($0); return .handled } }
        defer { clicks.close() }
        let field = try #require(clicks.rendered.field)
        let editor = try #require(clicks.rendered.window.fieldEditor(true, for: field) as? NSTextView)
        let notes = try #require(FilePaths.link("/srv/notes.md"))
        let at = try clicks.rendered.range(of: "the notes").location
        #expect(Self.follow(notes, in: field, editor: editor, at: at))
        #expect(Self.follow(notes.absoluteString, in: field, editor: editor, at: at))
        #expect(opened.urls == [notes, notes])

        let unattached = SelectableText.Field(labelWithAttributedString: NSAttributedString())
        #expect(!Self.follow(notes, in: unattached, editor: editor, at: 0))
    }

    /// Asks `field` to follow `link` as its field editor does when the link
    /// is clicked: true when the field followed it, false when the editor
    /// would open it with the system's handler.
    private static func follow(_ link: Any, in field: NSTextField, editor: NSTextView, at index: Int) -> Bool {
        let selector = NSSelectorFromString("textView:clickedOnLink:atIndex:")
        guard field.responds(to: selector), let method = field.method(for: selector) else { return false }
        typealias Follow = @convention(c) (AnyObject, Selector, NSTextView, AnyObject, Int) -> Bool
        return unsafeBitCast(method, to: Follow.self)(field, selector, editor, link as AnyObject, index)
    }
}
