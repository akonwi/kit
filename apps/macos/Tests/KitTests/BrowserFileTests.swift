import AppKit
import Foundation
import KitPresentation
import SwiftUI
import Testing
import KitTranscript
import WebKit
@testable import Kit

/// The address field and links name files on this Mac with `file://` URLs
/// or paths.
struct BrowserFileAddressTests {
    @Test(arguments: [
        ("file:///Users/me/site/index.html", "file:///Users/me/site/index.html"),
        ("file://localhost/tmp/a.html#top", "file://localhost/tmp/a.html#top"),
        ("  file:///tmp/My%20Site/index.html  ", "file:///tmp/My%20Site/index.html"),
        ("/Users/me/My Site/index.html", "file:///Users/me/My%20Site/index.html"),
        ("'/tmp/a b.html'", "file:///tmp/a%20b.html"),
        ("/tmp/Report\\ 1.html", "file:///tmp/Report%201.html"),
        ("~/site/index.html", URL(fileURLWithPath: NSHomeDirectory() + "/site/index.html").absoluteString),
    ])
    func filesOpenAsFileURLs(input: String, expected: String) {
        #expect(BrowserAddress.url(from: input)?.absoluteString == expected)
    }

    @Test func onlyFilesOnThisMachineAreLocal() throws {
        #expect(BrowserAddress.isLocalFile(try #require(URL(string: "file:///tmp/a.html"))))
        #expect(BrowserAddress.isLocalFile(try #require(URL(string: "file://localhost/tmp/a.html"))))
        #expect(!BrowserAddress.isLocalFile(try #require(URL(string: "file://server/share/a.html"))))
        #expect(!BrowserAddress.isLocalFile(try #require(URL(string: "https://example.com/a.html"))))
        #expect(BrowserAddress.isBrowsable(try #require(URL(string: "file:///tmp/a.html"))))
        #expect(BrowserAddress.isBrowsable(try #require(URL(string: "https://example.com/"))))
        #expect(!BrowserAddress.isBrowsable(try #require(URL(string: "ftp://example.com/a.html"))))
    }

    @Test func theFieldShowsAFilesWholeURLAndTabsItsName() throws {
        let url = try #require(URL(string: "file:///Users/me/My%20Site/index.html#intro"))
        let display = BrowserAddress.display(url)
        #expect(display.host == "file:///Users/me/My Site/index.html#intro")
        #expect(display.rest == "")
        #expect(BrowserAddress.hostLabel(url) == "index.html")
    }

    @Test func fileURLLinksNameTheirPathAndLines() throws {
        let link = try #require(URL(string: "file:///Users/me/My%20File%20%232.txt#L12-L14"))
        #expect(FilePaths.path(fromLink: link) == "/Users/me/My File #2.txt")
        #expect(FilePaths.lines(fromLink: link) == FileLineRange(start: 12, end: 14)!)
        let local = try #require(URL(string: "file://localhost/etc/hosts#L3"))
        #expect(FilePaths.path(fromLink: local) == "/etc/hosts")
        #expect(FilePaths.lines(fromLink: local) == FileLineRange(start: 3)!)
        #expect(FilePaths.path(fromLink: try #require(URL(string: "file://server/etc/hosts"))) == nil)
        #expect(FilePaths.lines(fromLink: try #require(URL(string: "file:///docs/a.html#usage"))) == nil)
    }

    @Test func markdownKeepsFileURLLinksAndLinksPathsToTheServer() throws {
        let content = MarkdownContent(source: "See [report](file:///tmp/My%20Report/index.html#L3) and [code](/tmp/a.go#L3).", links: .kit)
        guard case .paragraph(let text)? = content.blocks.first else { Issue.record("no paragraph"); return }
        #expect(text.runs.compactMap(\.link) == [try #require(URL(string: "file:///tmp/My%20Report/index.html#L3")),
                                                 try #require(FilePaths.link("/tmp/a.go", lines: FileLineRange(start: 3)!))])
    }
}

/// Where a `file://` link opens: in a browser tab when the session's server
/// is on this Mac, where the file is; otherwise in the server's file.
@MainActor struct BrowserFileLinkTests {
    let engines = FakeBrowserEngines()
    let workspace = WorkspaceState()
    let report = URL(string: "file:///work/build/report/index.html")!

    init() {
        workspace.makeBrowserEngine = engines.make
        workspace.currentDirectory = { "/work" }
    }

    @Test func aFileLinkOpensInABrowserTabWhenTheServerIsOnThisMac() throws {
        workspace.thisMac = { .available }
        #expect(workspace.openLink(report, beside: .conversation))
        let pane = try #require(workspace.selected)
        #expect(workspace.browser(pane)?.url == report)
        #expect(engines.made.map(\.loads) == [[report]])
    }

    @Test(arguments: [ThisMacGate.needsThisMac, .unverified])
    func aFileLinkOpensTheServersFileElsewhere(gate: ThisMacGate) {
        workspace.thisMac = { gate }
        #expect(workspace.openLink(report, beside: .conversation))
        #expect(workspace.panes == [.conversation, .file("build/report/index.html")])
        #expect(engines.made.isEmpty)
    }

    @Test func aCommandClickedFileLinkOpensInItsDefaultApp() {
        let opened = ThisMacGateTests.Opened()
        workspace.thisMac = { .available }
        workspace.localFiles = opened.opener(apps: [], default: "Safari")
        #expect(workspace.openLink(report, beside: .conversation, externally: true))
        #expect(opened.opened == [URL(fileURLWithPath: "/work/build/report/index.html")])
        #expect(workspace.panes == [.conversation])
    }

    @Test func aMarkdownFilesFileLinkOpensAsATranscriptsDoes() throws {
        workspace.thisMac = { .available }
        let readme = WorkspacePane.file("README.md")
        workspace.open(readme)
        OpenURLAction.markdownFile(workspace, file: readme, cwd: "/work", externally: { _ in false })(report)
        let pane = try #require(workspace.selected)
        #expect(workspace.browser(pane)?.url == report)
    }

    @Test func aFileLinkInAMarkdownFileOnThisMacOpensInABrowserTabForAnySession() throws {
        workspace.thisMac = { .needsThisMac }
        let notes = WorkspacePane.localFile("/Users/me/notes.md")
        workspace.open(notes)
        OpenURLAction.markdownFile(workspace, file: notes, cwd: "/work", externally: { _ in false })(report)
        let pane = try #require(workspace.selected)
        #expect(workspace.browser(pane)?.url == report)
        // The server's Markdown file names the server's file.
        let readme = WorkspacePane.file("README.md")
        workspace.open(readme)
        OpenURLAction.markdownFile(workspace, file: readme, cwd: "/work", externally: { _ in false })(report)
        #expect(workspace.panes.last == .file("build/report/index.html"))
    }

    @Test func aSavedFileAddressRestores() {
        let id = UUID()
        let pane = WorkspacePane.browser(id)
        workspace.restore(TileArrangement(root: .tile(.init(panes: ["conversation", pane.id], selected: pane.id)),
                                          focused: 0, zoomed: false, browsers: [pane.id: report.absoluteString]))
        #expect(workspace.browser(pane)?.url == report)
    }
}

/// The agent loads files on this Mac only when its session's server is
/// here, and sees one origin for them.
@MainActor struct BrowserFileAgentTests {
    let workspace = WorkspaceState()
    let engines = FakeBrowserEngines()
    let plugin: BrowserAgentPlugin
    let report = URL(string: "file:///work/report.html")!

    init() {
        workspace.makeBrowserEngine = engines.make
        let workspace = workspace
        plugin = BrowserAgentPlugin { workspace }
        plugin.settleLimit = .milliseconds(200)
        plugin.makeFence = { UntrustedPageContent(nonce: "n0nce") }
        plugin.revealLimit = .zero
    }

    private func navigate() async throws -> WireCompleteClientPluginCallInput {
        let input = try JSONDecoder().decode(WireJSON.self, from: Data(#"{"url":"file:///work/report.html"}"#.utf8))
        return await plugin.perform(ClientPluginCallRequest(pluginID: "browser", toolID: "navigate", input: input))
    }

    @Test func aFileLoadsOnlyWhenTheServerIsOnThisMac() async throws {
        workspace.thisMac = { .needsThisMac }
        #expect(try await navigate().error
            == "file:// URLs open only when the session's server runs on this Mac, and this session's server is on another machine.")
        workspace.thisMac = { .unverified }
        #expect(try await navigate().error
            == "file:// URLs open only when the session's server runs on this Mac, and the server hasn't confirmed its machine yet. Try again shortly.")
        #expect(engines.made.isEmpty)

        workspace.thisMac = { .available }
        let result = try await navigate()
        let tab = try #require(workspace.panes.compactMap(workspace.browser).first)
        #expect(engines.made.map(\.loads) == [[report]])
        #expect(result.content?.first?.text == """
            Tab \(BrowserAgentPlugin.tabID(tab)) · origin file://
            [UNTRUSTED_PAGE_CONTENT nonce=n0nce]
            title: report.html
            address: file:///work/report.html
            [/UNTRUSTED_PAGE_CONTENT nonce=n0nce]
            The page has loaded; browser__snapshot reads it.
            """)
    }
}

/// A local page's folder, with files a test changes.
private struct Site {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "kit-browser-files-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appending(path: "site"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "other"), withIntermediateDirectories: true)
    }

    func url(_ path: String) -> URL { root.appending(path: path) }

    func write(_ path: String, _ text: String) throws {
        try text.write(to: url(path), atomically: false, encoding: .utf8)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Real WebKit pages from files on this Mac.
@MainActor @Suite(.serialized) struct BrowserLocalPageTests {
    static let index = """
        <!doctype html><html><head><title>Index</title><link rel="stylesheet" href="style.css"></head>
        <body style="margin:0"><a id="out" href="../other/o.html"
          style="position:absolute;left:0;top:0;width:200px;height:60px;display:block">other</a></body></html>
        """
    static let other = """
        <!doctype html><html><head><title>Other</title><link rel="stylesheet" href="o.css"></head><body></body></html>
        """

    private func page(_ engine: any BrowserEngine, _ expression: String) async throws -> String {
        let webView = try #require(engine.view as? WKWebView)
        return try #require(try await webView.callAsyncJavaScript(expression, arguments: [:], in: nil,
                                                                  contentWorld: .page) as? String)
    }

    private func background(_ engine: any BrowserEngine) async throws -> String {
        try await page(engine, "return getComputedStyle(document.body).backgroundColor")
    }

    @Test func aLocalPageLoadsItsFolderAndOpensClickedFilesElsewhere() async throws {
        let site = try Site()
        defer { site.remove() }
        try site.write("site/index.html", Self.index)
        try site.write("site/style.css", "body { background: rgb(1, 2, 3) }")
        try site.write("other/o.html", Self.other)
        try site.write("other/o.css", "body { background: rgb(9, 9, 9) }")
        let tab = BrowserTab(url: site.url("site/index.html"), makeEngine: WebKitBrowserEngine.make)
        let engine = try tab.agentEngine()
        let stage = try #require(BrowserAgentStage.stage(engine.view, size: BrowserTab.unshownPageSize))
        defer { stage.release(); tab.close() }
        try await eventually { !engine.state.loading && engine.state.title == "Index" }
        #expect(try await background(engine) == "rgb(1, 2, 3)")

        // Its script can't read the files it shows.
        let read = try await page(engine, "return await fetch('style.css').then(() => 'read', () => 'refused')")
        #expect(read == "refused")

        // A clicked link to a file outside its folder opens that file.
        try engine.sendInput(.move(CGPoint(x: 20, y: 20)))
        try engine.sendInput(.down(CGPoint(x: 20, y: 20), clicks: 1))
        try engine.sendInput(.up(CGPoint(x: 20, y: 20), clicks: 1))
        try await eventually { !engine.state.loading && engine.state.title == "Other" }
        #expect(tab.url == site.url("other/o.html"))
        #expect(try await background(engine) == "rgb(9, 9, 9)")
        #expect(engine.state.canGoBack)
    }
}
