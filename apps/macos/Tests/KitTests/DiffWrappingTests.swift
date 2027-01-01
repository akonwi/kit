import AppKit
import KitConversationUI
import KitPresentation
import SwiftUI
import Testing
@testable import Kit

/// A unified diff, in a diff fence or in tool output, wraps its long lines
/// at the width it's given: each continues two columns past its own
/// indentation, a row's height a line, on its line's fill; hunk and file
/// name lines wrap too, and nothing scrolls sideways.
@MainActor struct DiffWrappingTests {
    static let hunk = "@@ -88,7 +88,9 @@ final class SessionStore: ObservableObject { func restore(_ snapshot: Snapshot) async"
    static let added = "        let sessions = try await client.sessions(matching: snapshot.query, limit: snapshot.pageSize, includeArchived: true)"
    static let fence = hunk + "\n"
        + "     func restore(_ snapshot: Snapshot) async throws {\n"
        + "-        let sessions = try await client.sessions(matching: snapshot.query, limit: 50)\n"
        + "+" + added + "\n"
        + "+        self.archivedCount = sessions.filter(\\.isArchived).count\n"
        + "         self.items = sessions\n"
        + "     }\n"
    static let output = "diff --git a/SessionStore.swift b/SessionStore.swift\n--- a/SessionStore.swift\n+++ b/SessionStore.swift\n" + fence

    /// A view laid out at `width`, at its own height, with no window.
    @MainActor struct Shown {
        let host: NSView

        init(_ view: some View, width: CGFloat) {
            let theme = MicaTheme(dark: true)
            let host = NSHostingView(rootView: view.frame(width: width).environment(\.mica, theme).background(theme.surface))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            self.host = host
        }

        func find<View: NSView>(_ type: View.Type, in view: NSView? = nil) -> [View] {
            let view = view ?? host
            return ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { find(type, in: $0) }
        }

        /// The diff's text views, top to bottom: its hunks and lines.
        var texts: [CodeNSTextView] {
            find(CodeNSTextView.self).sorted { frame($0).minY < frame($1).minY }
        }

        /// A view's frame in the host, top down.
        func frame(_ view: NSView) -> CGRect {
            let rect = view.convert(view.bounds, to: host)
            return host.isFlipped ? rect : CGRect(x: rect.minX, y: host.bounds.height - rect.maxY, width: rect.width, height: rect.height)
        }
    }

    /// A text view's line fragments: where each starts, in columns of its
    /// font, how tall it is, and the text it holds.
    func fragments(_ code: CodeNSTextView) throws -> [(column: CGFloat, height: CGFloat, text: String)] {
        let manager = try #require(code.layoutManager)
        let container = try #require(code.textContainer)
        let font = try #require(code.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let column = NSAttributedString(string: " ", attributes: [.font: font]).size().width
        manager.ensureLayout(for: container)
        var result: [(CGFloat, CGFloat, String)] = []
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, used, _, glyphs, _ in
            let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            result.append(((used.minX / column).rounded(), rect.height, (code.string as NSString).substring(with: characters)))
        }
        return result
    }

    /// In a 400-point fence, the long added line wraps into rows 20 points
    /// tall: its first at its indentation as written, the rest ten columns
    /// in, two past its eight. Its text view is exactly those rows tall, so
    /// the row and its fill hold every continuation. The fence doesn't
    /// scroll sideways.
    @Test func aFenceWrapsLongLinesUnderTheirIndentation() throws {
        let shown = Shown(DiffFence(language: "diff", source: Self.fence), width: 400)
        #expect(shown.find(NSScrollView.self).isEmpty)
        let texts = shown.texts
        #expect(texts.map(\.string) == [Self.hunk, "    func restore(_ snapshot: Snapshot) async throws {",
            "        let sessions = try await client.sessions(matching: snapshot.query, limit: 50)", Self.added,
            "        self.archivedCount = sessions.filter(\\.isArchived).count", "        self.items = sessions", "    }"])
        for text in texts { #expect(shown.frame(text).maxX <= 400) }

        let added = try fragments(texts[3])
        #expect(added.count >= 3)
        #expect(added.map(\.column) == [0] + Array(repeating: 10, count: added.count - 1))
        #expect(added.allSatisfy { $0.height == 20 })
        #expect(added.map(\.text).joined() == Self.added)
        #expect(texts[3].frame.height == 20 * CGFloat(added.count))

        // A short line is one row, as before.
        #expect(try fragments(texts[5]).map(\.height) == [20])
        #expect(texts[5].frame.height == 20)
    }

    /// The hunk line wraps two columns in, as it has no indentation.
    @Test func hunkLinesWrapTwoColumnsIn() throws {
        let shown = Shown(DiffFence(language: "diff", source: Self.fence), width: 400)
        let hunk = try fragments(try #require(shown.texts.first))
        #expect(hunk.count >= 2)
        #expect(hunk.map(\.column) == [0] + Array(repeating: 2, count: hunk.count - 1))
        #expect(hunk.map(\.text).joined() == Self.hunk)
    }

    /// The changed and context rows stack with no gap or overlap: each
    /// row, fill included, is as tall as its wrapped text.
    @Test func rowsAreAsTallAsTheirWrappedLines() {
        let shown = Shown(DiffFence(language: "diff", source: Self.fence), width: 400)
        let rows = shown.texts.dropFirst().map(shown.frame)
        for (above, below) in zip(rows, rows.dropFirst()) {
            #expect(below.minY == above.maxY)
        }
    }

    /// Tool output's diff, at 11 points in a 440-point well, wraps the same
    /// way instead of cutting the line off.
    @Test func toolOutputWrapsLongLinesUnderTheirIndentation() throws {
        let shown = Shown(UnifiedDiffView(diff: UnifiedDiff(Self.output)), width: 440)
        let texts = shown.texts
        #expect(texts.count == 7)
        let added = try fragments(texts[3])
        #expect(added.count >= 2)
        #expect(added.map(\.column) == [0] + Array(repeating: 10, count: added.count - 1))
        #expect(added.allSatisfy { $0.height == 18 })
        #expect(added.map(\.text).joined() == Self.added)
    }

    /// A file name too long for the width wraps onto more lines.
    @Test func fileNamesWrap() {
        let path = "+++ b/apps/macos/Sources/Kit/Views/Transcript/Presentation/ToolCallDetailPresentation.swift\n"
        let diff = UnifiedDiff("diff --git a/x b/x\n--- a/x\n" + path + "@@ -1 +1 @@\n-a\n+b\n")
        let narrow = Shown(UnifiedDiffView(diff: diff), width: 240).host.fittingSize.height
        let wide = Shown(UnifiedDiffView(diff: diff), width: 1200).host.fittingSize.height
        #expect(narrow > wide)
    }
}
