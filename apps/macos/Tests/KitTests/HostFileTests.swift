import AppKit
import Foundation
import KitPresentation
import KitTranscript
import Testing
@testable import Kit

struct LocalFileReadTests {
    private func file(_ name: String, _ data: Data) throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url.path
    }

    @Test func readsTextWithTheServersBounds() throws {
        let path = try file("notes.md", Data("# Notes\nsecond\n".utf8))
        #expect(try ViewedFile.readLocal(path: path) == ViewedFile(path: path, size: 15, content: .text("# Notes\nsecond\n", truncated: false)))
        let long = try file("long.log", Data(String(repeating: "x\n", count: ViewedFile.maxTextLines + 3).utf8))
        let read = try ViewedFile.readLocal(path: long)
        #expect(read.content == .text(String(repeating: "x\n", count: ViewedFile.maxTextLines), truncated: true))
        #expect(read.size == Int64(2 * (ViewedFile.maxTextLines + 3)))
    }

    @Test func readsSupportedImagesWithTheirSize() throws {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let path = try file("shot.png", png)
        #expect(try ViewedFile.readLocal(path: path) == ViewedFile(path: path, size: Int64(png.count), content: .image(png, mediaType: "image/png", width: 3, height: 2)))
    }

    @Test func refusesWhatItCannotShow() throws {
        #expect(throws: ViewedFileError.unsupported) { try ViewedFile.readLocal(path: try file("a.bin", Data([0x7F, 0x45, 0x00, 0x01]))) }
        #expect(throws: ViewedFileError.unsupported) { try ViewedFile.readLocal(path: try file("bad.txt", Data([0xC3, 0x28]))) }
        let directory = (try file("x", Data()) as NSString).deletingLastPathComponent
        #expect(throws: ViewedFileError.notFile) { try ViewedFile.readLocal(path: directory) }
        #expect(throws: ViewedFileError.notFound) { try ViewedFile.readLocal(path: directory + "/missing.txt") }
        #expect(throws: ViewedFileError.invalidPath) { try ViewedFile.readLocal(path: "relative.txt") }
        let fifo = directory + "/pipe"
        #expect(mkfifo(fifo, 0o600) == 0)
        #expect(throws: ViewedFileError.notFile) { try ViewedFile.readLocal(path: fifo) }
    }

    @Test func cutsAPreviewAtACharacterBoundary() throws {
        let text = String(repeating: "a", count: ViewedFile.maxTextBytes - 1) + "é"
        let (preview, truncated) = try ViewedFile.preview(Data(text.utf8), complete: false)
        #expect(preview == String(repeating: "a", count: ViewedFile.maxTextBytes - 1))
        #expect(truncated)
    }
}

/// Which pane a path opens, and the links the transcript makes of paths.
@MainActor
struct FilePathsTests {
    @Test func serverPathsOpenWorkspaceFilesInsideTheDirectoryAndHostFilesOutside() {
        #expect(FilePaths.serverPane(for: "/repo/Sources/a.swift", cwd: "/repo") == .file("Sources/a.swift"))
        #expect(FilePaths.serverPane(for: "Sources/a.swift", cwd: "/repo") == .file("Sources/a.swift"))
        #expect(FilePaths.serverPane(for: "/var/log/system.log", cwd: "/repo") == .hostFile("/var/log/system.log"))
        #expect(FilePaths.serverPane(for: "../other/b.go", cwd: "/repo") == .hostFile("/other/b.go"))
        #expect(FilePaths.serverPane(for: "/repo/../etc//hosts", cwd: "/repo") == .hostFile("/etc/hosts"))
        #expect(FilePaths.serverPane(for: "~/notes.md", cwd: "/repo") == .hostFile("~/notes.md"))
        #expect(FilePaths.serverPane(for: "/etc/hosts", cwd: nil) == .hostFile("/etc/hosts"))
        #expect(FilePaths.serverPane(for: "a.txt", cwd: nil) == nil)
        #expect(FilePaths.serverPane(for: "", cwd: "/repo") == nil)
    }

    @Test func typedPathsLoseQuotesEscapesAndFileSchemes() {
        #expect(FilePaths.typed("  /var/log/app.log\n") == "/var/log/app.log")
        #expect(FilePaths.typed("'/Users/me/My File.txt'") == "/Users/me/My File.txt")
        #expect(FilePaths.typed(#"/Users/me/My\ File\ (1).txt"#) == "/Users/me/My File (1).txt")
        #expect(FilePaths.typed("file:///Users/me/My%20File.txt") == "/Users/me/My File.txt")
        #expect(FilePaths.typed("~/notes.md") == "~/notes.md")
        #expect(FilePaths.typed("~") == "~")
        #expect(FilePaths.typed("Sources/a.swift") == nil)
        #expect(FilePaths.typed("main") == nil)
        #expect(FilePaths.typed("file://server/share/a.txt") == nil)
    }

    @Test func linksRoundTripPathsWithSpaces() throws {
        let url = try #require(FilePaths.link("/Users/me/My File #2.txt"))
        #expect(url.scheme == "kit-file")
        #expect(FilePaths.path(fromLink: url) == "/Users/me/My File #2.txt")
        #expect(FilePaths.path(fromLink: URL(string: "https://example.com/a")!) == nil)
    }

    @Test func codeSpansThatAreExactlyAPathBecomeLinks() {
        #expect(FilePaths.codePath("/var/log/system.log") == "/var/log/system.log")
        #expect(FilePaths.codePath("~/.zshrc") == "~/.zshrc")
        for code in ["/", "/usr/local/", "/v1/sessions/{id}", "/tmp/*.log", "ls /tmp", "https://a.b/c", "//network", "src/a.go", "$HOME/a"] {
            #expect(FilePaths.codePath(code) == nil, "\(code)")
        }
    }

    @Test func markdownLinkDestinationsNameFiles() {
        #expect(FilePaths.linkedPath(destination: "/Users/me/a.md") == "/Users/me/a.md")
        #expect(FilePaths.linkedPath(destination: "docs/adrs/0050.md#L12") == "docs/adrs/0050.md")
        #expect(FilePaths.linkedPath(destination: "file:///etc/hosts") == "/etc/hosts")
        #expect(FilePaths.linkedPath(destination: "My%20Notes.md") == "My Notes.md")
        #expect(FilePaths.linkedPath(destination: "https://example.com") == nil)
        #expect(FilePaths.linkedPath(destination: "#section") == nil)
    }

    @Test func markdownTurnsPathsIntoFileLinks() throws {
        let content = MarkdownContent(source: "See `/var/log/app.log`, `/v1/sessions/{id}`, [notes](/Users/me/notes.md), and [site](https://example.com).", links: .kit)
        guard case .paragraph(let text)? = content.blocks.first else { Issue.record("no paragraph"); return }
        let links = text.runs.compactMap { run in run.link.map { (String(text[run.range].characters), $0) } }
        #expect(links.map(\.0) == ["/var/log/app.log", "notes", "site"])
        #expect(links.map(\.1) == [FilePaths.link("/var/log/app.log")!, FilePaths.link("/Users/me/notes.md")!, URL(string: "https://example.com")!])
    }

    @Test func aFileLinkOpensBesideTheTranscriptOnTheServer() {
        let workspace = WorkspaceState()
        workspace.currentDirectory = { "/repo" }
        #expect(workspace.openLink(FilePaths.link("/etc/hosts")!, beside: .conversation))
        #expect(workspace.selected == .hostFile("/etc/hosts"))
        #expect(workspace.openLink(FilePaths.link("/repo/README.md")!, beside: .conversation, externally: true))
        #expect(workspace.selected == .file("README.md"))
        #expect(workspace.panes == [.conversation, .hostFile("/etc/hosts"), .file("README.md")])
    }

    @Test func aHomePathOpensTheTabOfTheAbsolutePathTheServerReports() async throws {
        let workspace = WorkspaceState()
        workspace.currentDirectory = { "/repo" }
        workspace.locateHostPath = { path in
            ["~/notes.md": "/Users/me/notes.md", "~/repo/README.md": "/repo/README.md"][path]
        }
        workspace.open(.hostFile("/Users/me/notes.md"))
        workspace.select(.conversation)
        let lines = FileLineRange(start: 2, end: 3)!
        workspace.open(.hostFile("~/notes.md"), beside: .conversation, revealing: lines)
        try await eventually { workspace.selected == .hostFile("/Users/me/notes.md") }
        #expect(workspace.panes == [.conversation, .hostFile("/Users/me/notes.md")])
        #expect(workspace.lineReveal(for: .hostFile("/Users/me/notes.md"))?.lines == lines)

        // A home path in the working directory opens its workspace file.
        workspace.open(.hostFile("~/repo/README.md"))
        try await eventually { workspace.selected == .file("README.md") }

        // A path the server can't report opens as named, to say why.
        workspace.open(.hostFile("~/gone.md"))
        try await eventually { workspace.selected == .hostFile("~/gone.md") }
        #expect(workspace.panes == [.conversation, .hostFile("/Users/me/notes.md"), .file("README.md"), .hostFile("~/gone.md")])
    }

    @Test func aLaterOpeningAbandonsAHomePathStillBeingFound() async throws {
        let workspace = WorkspaceState()
        workspace.locateHostPath = { path in "/Users/me/" + path.dropFirst(2) }
        workspace.open(.hostFile("~/first.md"))
        workspace.open(.hostFile("~/second.md"))
        try await eventually { workspace.selected == .hostFile("/Users/me/second.md") }
        #expect(workspace.panes == [.conversation, .hostFile("/Users/me/second.md")])
    }

    @Test func externalFilePanesKeepTheirPathsThroughRestoration() {
        #expect(WorkspacePane.hostFile("/var/log/a: b.log").id == "host-file:/var/log/a: b.log")
        #expect(WorkspacePane(id: "host-file:/var/log/a: b.log") == .hostFile("/var/log/a: b.log"))
        #expect(WorkspacePane(id: "local-file:/Users/me/shot.png") == .localFile("/Users/me/shot.png"))
        #expect(WorkspacePane(id: "host-file:") == nil)
        #expect(WorkspacePane.hostFile("/var/log/app.log").title == "app.log")
        #expect(WorkspacePane.hostFile("~").title == "~")
        #expect(WorkspacePane.localFile("/Users/me/shot.png").title == "shot.png")
    }

    @Test func imageToolCallsLinkTheirFiles() {
        let call = ToolActivity(id: "tool", name: "show_image", summary: "show_image", output: "", arguments: #"{"path":"/tmp/shot.png"}"#,
                                failed: false, status: "Completed", details: nil)
        #expect(ToolPresentation(call).link == .file("/tmp/shot.png"))
    }

    @Test func externalFileFooterNamesTheSizeAndTruncation() {
        #expect(ExternalFilePhase.footer(size: 12) + FileFooter.truncation(previewTruncated: false, whole: nil, download: nil) == "Read-only · 12 bytes")
        #expect(ExternalFilePhase.footer(size: 2_048) + FileFooter.truncation(previewTruncated: true, whole: nil, download: nil) == "Read-only · 2 KB · Preview truncated")
    }

    @Test func typedPathsOpenTheirPaneAndCloseThePicker() throws {
        let store = SessionStore(fixture: try Fixture.load())
        store.showFiles(intent: "open")
        store.openTypedPath("/etc/hosts")
        #expect(store.ui.workspace.selected == .hostFile("/etc/hosts"))
        #expect(store.ui.filePicker == false)
        #expect(FileMentionPicker.typedPathDetail == "Opens on the session’s server · Open File on This Mac… (⇧⌘O) opens a file here")
    }
}

@MainActor struct ExternalFileLoaderTests {
    private typealias Version = ExternalFileLoader.Version
    private func text(_ source: String) -> ViewedFile {
        ViewedFile(path: "/tmp/notes.md", size: Int64(source.utf8.count), content: .text(source, truncated: false))
    }

    @Test func theFirstReadShowsLoadingThenTheFile() async {
        let loader = ExternalFileLoader()
        let first = Version(attempt: 0, activity: 0)
        #expect(loader.phase == .loading)
        #expect(loader.needsRead(first, visible: true))
        #expect(loader.waitsForActivityToSettle(first) == false)
        await loader.load(first) { self.text("one") }
        #expect(loader.phase == .loaded(text("one"), nil))
        #expect(loader.reading == false)
        #expect(loader.needsRead(first, visible: true) == false)
    }

    @Test func activityRereadsTheFileWhileTheOldOneStaysOnScreen() async {
        let loader = ExternalFileLoader()
        await loader.load(Version(attempt: 0, activity: 0)) { self.text("one") }
        let afterActivity = Version(attempt: 0, activity: 1)
        #expect(loader.needsRead(afterActivity, visible: true))
        #expect(loader.waitsForActivityToSettle(afterActivity))
        await loader.load(afterActivity) {
            #expect(loader.phase == .loaded(self.text("one"), nil))
            #expect(loader.reading)
            return self.text("two")
        }
        #expect(loader.phase == .loaded(text("two"), nil))
        #expect(loader.reading == false)
    }

    @Test func refreshRereadsAtOnceAndKeepsTheFileOnScreen() async {
        let loader = ExternalFileLoader()
        await loader.load(Version(attempt: 0, activity: 0)) { self.text("one") }
        let refresh = Version(attempt: 1, activity: 0)
        #expect(loader.needsRead(refresh, visible: true))
        #expect(loader.waitsForActivityToSettle(refresh) == false)
        await loader.load(refresh) {
            #expect(loader.phase == .loaded(self.text("one"), nil))
            return self.text("two")
        }
        #expect(loader.phase == .loaded(text("two"), nil))
    }

    @Test func aHiddenTabRereadsWhenItShowsAgain() async {
        let loader = ExternalFileLoader()
        await loader.load(Version(attempt: 0, activity: 0)) { self.text("one") }
        let afterActivity = Version(attempt: 0, activity: 1)
        #expect(loader.needsRead(afterActivity, visible: false) == false)
        #expect(loader.needsRead(afterActivity, visible: true))
    }

    @Test func aFailedReloadKeepsTheFileAndSaysWhy() async {
        let loader = ExternalFileLoader()
        await loader.load(Version(attempt: 0, activity: 0)) { self.text("one") }
        await loader.load(Version(attempt: 0, activity: 1)) { throw ViewedFileError.notFound }
        #expect(loader.phase == .loaded(text("one"), nil))
        #expect(loader.note == "This file doesn’t exist.")
        #expect(loader.needsRead(Version(attempt: 0, activity: 1), visible: true) == false)
        await loader.load(Version(attempt: 1, activity: 1)) { self.text("two") }
        #expect(loader.phase == .loaded(text("two"), nil))
        #expect(loader.note == nil)
    }

    @Test func aFirstReadThatFailsShowsTheFailure() async {
        let loader = ExternalFileLoader()
        await loader.load(Version(attempt: 0, activity: 0)) { throw ViewedFileError.permissionDenied }
        #expect(loader.phase == .failed("Kit doesn’t have permission to read this file."))
        #expect(loader.note == nil)
    }

    @Test func aCancelledReadLeavesTheFileAndTheVersionUnread() async {
        let loader = ExternalFileLoader()
        await loader.load(Version(attempt: 0, activity: 0)) { self.text("one") }
        let afterActivity = Version(attempt: 0, activity: 1)
        await loader.load(afterActivity) { throw CancellationError() }
        #expect(loader.phase == .loaded(text("one"), nil))
        #expect(loader.note == nil)
        #expect(loader.reading == false)
        #expect(loader.needsRead(afterActivity, visible: true))
    }
}
