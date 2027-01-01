import AppKit
import CodeEditLanguages
@preconcurrency import CodeEditSourceEditor
import CodeEditTextView
import Testing
import SwiftUI
import Observation
@testable import Kit

@MainActor
@Suite(.serialized)
struct FileEditorTests {
    @Test func accessibilityRejectsInvalidRangesWithoutCrashing() {
        _ = NSApplication.shared
        EditorAccessibility.install()
        let controller = TextViewController(string: "let value = 1\n", language: .swift,
            configuration: FileEditorTheme.configuration(MicaTheme(dark: false)), cursorPositions: [])
        _ = controller.view
        #expect(controller.textView.accessibilityFrame(for: NSRange(location: NSNotFound, length: 1)) == .zero)
        #expect(controller.textView.accessibilityFrame(for: NSRange(location: Int.max - 1, length: 5)) == .zero)
        #expect(controller.textView.accessibilityFrame(for: NSRange(location: 0, length: 0)) == .zero)
        #expect(controller.textView.accessibilityString(for: NSRange(location: 0, length: 3)) == "let")
    }

    @Test func scratchpadSupportsEditingAndUndo() {
        _ = NSApplication.shared
        let source = "# Notes\n"
        let controller = TextViewController(string: source, language: .markdown,
            configuration: FileEditorTheme.configuration(MicaTheme(dark: false), isEditable: true, wrapLines: true),
            cursorPositions: [])
        _ = controller.view
        controller.textView.selectAll(nil)
        controller.textView.insertText("# Updated notes\n", replacementRange: controller.textView.selectedRange())
        #expect(controller.textView.string == "# Updated notes\n")
        controller.textView.undoManager?.undo()
        #expect(controller.textView.string == source)
    }

    @Test func readOnlyEditorRetainsSelectionAndRejectsTyping() {
        _ = NSApplication.shared
        let source = "let greeting = \"Hello 🌿\"\n"
        let controller = TextViewController(string: source, language: .swift,
            configuration: FileEditorTheme.configuration(MicaTheme(dark: false)), cursorPositions: [])
        _ = controller.view
        controller.textView.selectAll(nil)
        #expect(controller.textView.selectedRange() == NSRange(location: 0, length: source.utf16.count))
        controller.textView.insertText("replacement", replacementRange: controller.textView.selectedRange())
        #expect(controller.textView.string == source)
        #expect(controller.textView.isSelectable)
    }

    @Test func changedContentPreservesRenderedSelectionAndScroll() async throws {
        let document = RefreshDocument()
        let host = NSHostingController(rootView: RefreshHarness(document: document))
        host.sizingOptions = []
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 500, height: 250))
        window.contentViewController = host
        window.setContentSize(NSSize(width: 500, height: 250))
        host.view.layoutSubtreeIfNeeded()
        window.orderFront(nil)
        defer { window.close() }
        func editor(_ controller: NSViewController) -> TextViewController? {
            func find(_ view: NSView) -> TextViewController? {
                if let value = view.nextResponder as? TextViewController { return value }
                return view.subviews.compactMap { find($0) }.first
            }
            return find(controller.view)
        }
        try await Task.sleep(for: .milliseconds(250))
        let original = try #require(editor(host))
        try #require(original.view.window === window)
        try #require(original.scrollView.contentView.bounds.size == NSSize(width: 500, height: 250))
        #expect(original.scrollView.contentInsets == NSEdgeInsets(top: 1, left: 0, bottom: 1, right: 0))
        original.setCursorPositions([CursorPosition(range: NSRange(location: 30, length: 5))])
        original.scrollView.contentView.scroll(to: CGPoint(x: 0, y: 400))
        original.scrollView.reflectScrolledClipView(original.scrollView.contentView)
        try await Task.sleep(for: .milliseconds(150))
        // Capture the same state the editor reports during ordinary selection/scroll.
        document.position = SourceEditorState(cursorPositions: original.cursorPositions,
            scrollPosition: original.scrollView.contentView.bounds.origin)
        let saved = document.position.scrollPosition!
        document.source += "\n// Updated file"
        try await Task.sleep(for: .milliseconds(300))
        let refreshed = try #require(editor(host))
        try #require(refreshed.view.window === window)
        try #require(refreshed.scrollView.contentView.bounds.size == NSSize(width: 500, height: 250))
        #expect(refreshed.scrollView.contentInsets == NSEdgeInsets(top: 1, left: 0, bottom: 1, right: 0))
        #expect(refreshed.textView.string.hasSuffix("// Updated file"))
        #expect(refreshed.textView.selectedRange() == NSRange(location: 30, length: 5))
        #expect(abs(refreshed.scrollView.contentView.bounds.origin.y - saved.y) < 2)
        document.source = "short"
        try await Task.sleep(for: .milliseconds(200))
        #expect(try #require(editor(host)).textView.selectedRange() == NSRange(location: 5, length: 0))
    }

    @Test func scratchpadRemoteUpdateKeepsNativeSelection() async throws {
        let workspace = WorkspaceState(demo: false)
        let source = (0..<150).map { "- note \($0)" }.joined(separator: "\n")
        workspace.scratchpadState.observe(ScratchpadRecord(owner: "root", content: source,
            revision: 1, updatedAt: "2026-09-20T12:00:00Z"))
        let host = NSHostingController(rootView: ScratchpadHarness(workspace: workspace))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 500, height: 250))
        window.contentViewController = host; window.orderFront(nil)
        defer { window.close() }
        func editor(_ view: NSView) -> TextViewController? {
            if let value = view.nextResponder as? TextViewController { return value }
            return view.subviews.compactMap(editor).first
        }
        try await Task.sleep(for: .milliseconds(250))
        let controller = try #require(editor(host.view))
        controller.setCursorPositions([CursorPosition(range: NSRange(location: 30, length: 5))])
        controller.scrollView.contentView.scroll(to: CGPoint(x: 0, y: 200))
        controller.scrollView.reflectScrolledClipView(controller.scrollView.contentView)
        try await Task.sleep(for: .milliseconds(150))
        let scroll = controller.scrollView.contentView.bounds.origin.y
        workspace.scratchpadPosition = SourceEditorState(cursorPositions: controller.cursorPositions,
            scrollPosition: controller.scrollView.contentView.bounds.origin)
        workspace.scratchpadState.observe(ScratchpadRecord(owner: "root", content: source + "\n- remote note",
            revision: 2, updatedAt: "2026-09-20T12:00:01Z"))
        try await Task.sleep(for: .milliseconds(300))
        let refreshed = try #require(editor(host.view))
        #expect(refreshed.textView.string.hasSuffix("- remote note"))
        #expect(refreshed.textView.selectedRange() == NSRange(location: 30, length: 5))
        #expect(abs(refreshed.scrollView.contentView.bounds.origin.y - scroll) < 3)
    }

    @Test func scratchpadWrapsLinesInsideTheEditor() async throws {
        let workspace = WorkspaceState(demo: false)
        let source = Array(repeating: "wrap", count: 80).joined(separator: " ")
        workspace.scratchpadState.observe(ScratchpadRecord(owner: "root", content: source,
            revision: 1, updatedAt: "2026-09-20T12:00:00Z"))
        let host = NSHostingController(rootView: ScratchpadHarness(workspace: workspace))
        host.sizingOptions = []
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 320, height: 240))
        window.contentViewController = host; window.setContentSize(NSSize(width: 320, height: 240))
        window.orderFront(nil)
        defer { window.close() }
        func editor(_ view: NSView) -> TextViewController? {
            if let value = view.nextResponder as? TextViewController { return value }
            return view.subviews.compactMap(editor).first
        }
        func rows() -> [NSRect] {
            (editor(host.view)?.textView.subviews ?? []).compactMap { $0 as? LineFragmentView }
                .filter { $0.lineFragment != nil }.map { $0.convert($0.bounds, to: nil) }
        }
        // 80 words of 5 characters wrap onto many rows, and each row ends inside the text area.
        try await eventually { rows().count > 1 }
        let controller = try #require(editor(host.view))
        let visible = controller.scrollView.contentView.convert(controller.scrollView.contentView.bounds, to: nil)
        for row in rows() { #expect(row.maxX <= visible.maxX, "row \(row) ends past the editor at \(visible.maxX)") }
    }

    @Test func aLargeDocumentBuildsViewsOnlyForTheLinesOnScreen() {
        // The annotated editor creates its controller with the document's
        // text; that must lay out only what's on screen.
        _ = NSApplication.shared
        let lines = (1...20_000).map { "line \($0)\n" }
        let source = lines.joined()
        let controller = TextViewController(string: source, language: .default,
            configuration: FileEditorTheme.configuration(MicaTheme(dark: false)), cursorPositions: [], highlightProviders: [])
        func rows() -> [LineFragmentView] {
            controller.textView.subviews.compactMap { $0 as? LineFragmentView }.filter { $0.lineFragment != nil }
        }
        // Off screen, nothing is laid out yet.
        #expect(rows().count == 0)
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentViewController = controller; window.orderFront(nil)
        defer { window.close() }
        window.layoutIfNeeded(); window.displayIfNeeded()
        let shown = rows().sorted { $0.frame.minY < $1.frame.minY }
            .map { (source as NSString).substring(with: $0.lineFragment!.documentRange) }
        // The first lines, in order, and no more than fill the window and
        // its layout margin.
        #expect(shown.count > 20 && shown.count < 100, "\(shown.count) rows")
        #expect(shown == Array(lines.prefix(shown.count)))
    }

    @Test func aLineWiderThanTheEditorScrollsToItsEnd() throws {
        _ = NSApplication.shared
        let source = (0..<300).map { String(format: "%09d|", $0 * 10) }.joined()
        let controller = TextViewController(string: source, language: .default,
            configuration: FileEditorTheme.configuration(MicaTheme(dark: false)), cursorPositions: [], highlightProviders: [])
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 600, height: 200))
        window.contentViewController = controller; window.orderFront(nil)
        defer { window.close() }
        window.layoutIfNeeded(); window.displayIfNeeded()
        let clip = controller.scrollView.contentView
        let document = try #require(controller.scrollView.documentView)
        clip.scroll(to: NSPoint(x: document.frame.width - clip.bounds.width, y: 0))
        controller.scrollView.reflectScrolledClipView(clip)
        window.layoutIfNeeded(); window.displayIfNeeded()
        // Scrolled to the right, the editor shows the line's last characters.
        let last = try #require(controller.textView.layoutManager.rectForOffset(source.utf16.count - 1))
        #expect(clip.bounds.contains(last), "last character at \(last), visible \(clip.bounds)")
        // The middle of the view is within its last screenful of characters.
        let middle = try #require(controller.textView.layoutManager.textOffsetAtPoint(NSPoint(x: clip.bounds.midX, y: last.midY)))
        let shown = Int(clip.bounds.width / last.width)
        #expect((source.utf16.count - shown)..<source.utf16.count ~= middle, "offset \(middle) at the middle of the view")
    }

    @Test func theMinimapLaysOutLinesOnlyWhenShown() throws {
        _ = NSApplication.shared
        let source = (1...200).map { "line \($0)" }.joined(separator: "\n")
        let controller = TextViewController(string: source, language: .default,
            configuration: FileEditorTheme.configuration(MicaTheme(dark: false)), cursorPositions: [], highlightProviders: [])
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 600, height: 300))
        window.contentViewController = controller; window.orderFront(nil)
        defer { window.close() }
        window.layoutIfNeeded(); window.displayIfNeeded()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let minimap = try #require(all(controller.view).compactMap { $0 as? MinimapView }.first)
        func rows() -> Int {
            minimap.contentView.subviews.compactMap { $0 as? LineFragmentView }.filter { $0.lineFragment != nil }.count
        }
        // The file editor hides the minimap, which then costs no layout.
        #expect(minimap.isHidden)
        #expect(rows() == 0)
        controller.configuration.peripherals.showMinimap = true
        window.layoutIfNeeded(); window.displayIfNeeded()
        #expect(!minimap.isHidden)
        #expect(rows() > 20, "\(rows()) minimap rows")
    }

    @Test func aLongLineMeasuresAndHitTestsEveryCharacterInPlace() throws {
        _ = NSApplication.shared
        // Long enough to be typeset in several pieces.
        let source = (0..<1_000).map { String(format: "%09d|", $0 * 10) }.joined()
        let controller = TextViewController(string: source, language: .default,
            configuration: FileEditorTheme.configuration(MicaTheme(dark: false)), cursorPositions: [], highlightProviders: [])
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 600, height: 200))
        window.contentViewController = controller; window.orderFront(nil)
        defer { window.close() }
        window.layoutIfNeeded(); window.displayIfNeeded()
        let manager = controller.textView.layoutManager!
        let first = try #require(manager.rectForOffset(0))
        // Each character sits one advance after the one before it, and a
        // point inside it finds it.
        for offset in [1, 4_095, 4_096, 4_097, 8_191, 8_192, 9_999] {
            let rect = try #require(manager.rectForOffset(offset))
            #expect(abs(rect.minX - (first.minX + CGFloat(offset) * first.width)) < 0.5, "offset \(offset) at \(rect.minX)")
            #expect(manager.textOffsetAtPoint(NSPoint(x: rect.minX + rect.width / 4, y: rect.midY)) == offset)
        }
    }

    private final class InvisibleRecorder: InvisibleCharactersDelegate {
        var found: [Int] = []
        let triggerCharacters: Set<UInt16> = [0x20]
        func invisibleStyleShouldClearCache() -> Bool { false }
        func invisibleStyle(for character: UInt16, at range: NSRange, lineRange: NSRange) -> InvisibleCharacterStyle? {
            found.append(range.location)
            return nil
        }
    }

    @Test func aLongLineFindsEachInvisibleCharacterOnce() throws {
        _ = NSApplication.shared
        // Long enough to be typeset in several pieces, with a space every ten characters.
        let source = (0..<1_000).map { String(format: "%09d ", $0 * 10) }.joined()
        let controller = TextViewController(string: source, language: .default,
            configuration: FileEditorTheme.configuration(MicaTheme(dark: false)), cursorPositions: [], highlightProviders: [])
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 600, height: 200))
        window.contentViewController = controller; window.orderFront(nil)
        defer { window.close() }
        window.layoutIfNeeded(); window.displayIfNeeded()
        let recorder = InvisibleRecorder()
        controller.textView.layoutManager.invisibleCharacterDelegate = recorder
        let row = try #require(controller.textView.subviews.compactMap { $0 as? LineFragmentView }.first { $0.lineFragment != nil })
        let context = try #require(CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        try #require(row.renderer).draw(lineFragment: try #require(row.lineFragment), in: context, yPos: 0)
        #expect(recorder.found == (0..<1_000).map { $0 * 10 + 9 })
    }

    @Test func languagesFollowFilenameAndExtension() {
        #expect(ReadOnlyFileEditor.language(for: "main.go").id == CodeLanguage.go.id)
        #expect(ReadOnlyFileEditor.language(for: "View.swift").id == CodeLanguage.swift.id)
        #expect(ReadOnlyFileEditor.language(for: "Component.tsx").id == CodeLanguage.tsx.id)
        #expect(ReadOnlyFileEditor.language(for: "notes.unknown").id == CodeLanguage.default.id)
    }

    @Test func themeUsesImportedSyntaxAndRGBColors() {
        let theme = MicaTheme(dark: true, overrides: ["bg": "#102030"], syntaxOverrides: ["keyword": "#ff0000"])
        let result = FileEditorTheme.colors(theme)
        #expect(abs((result.background.usingColorSpace(.sRGB)?.redComponent ?? -1) - 16.0 / 255.0) < 0.00001)
        #expect(result.keywords.color.usingColorSpace(.sRGB)?.redComponent == 1)
        #expect(FileEditorTheme.colors(MicaTheme(dark: false)).background.colorSpace.colorSpaceModel == .rgb)
    }
}

@MainActor @Observable private final class RefreshDocument {
    var source = (0..<200).map { "let value\($0) = \($0)" }.joined(separator: "\n")
    var position = SourceEditorState()
}

private struct RefreshHarness: View {
    @Bindable var document: RefreshDocument
    var body: some View {
        ReadOnlyFileEditor(path: "test.swift", source: document.source, position: $document.position)
    }
}

private struct ScratchpadHarness: View {
    @Bindable var workspace: WorkspaceState
    var body: some View {
        ScratchpadEditor(text: $workspace.scratchpad, documentVersion: workspace.scratchpadState.documentVersion,
            editorState: $workspace.scratchpadPosition)
    }
}
