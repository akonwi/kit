import AppKit
import KitConversationUI
import SwiftUI
import Testing
@testable import Kit

/// A fenced code block in a full card wraps its long lines at the card's
/// width, continuing them under their indentation; a fence drawn with
/// box-drawing characters keeps its columns and scrolls sideways.
@MainActor struct CodeBlockTests {
    static let width: CGFloat = 400
    /// The card's body inset on each side.
    static let inset: CGFloat = 14
    static let code = "func fetch(_ url: URL) async throws -> Data {\n"
        + "    let (data, response) = try await session.data(from: url, delegate: metrics, retries: 3)\n"
        + "    return data\n}\n"
    static let tree = "apps/macos\n├── CodeTextView.swift\n└── NativeTranscript.swift   the reused rows of the transcript and their measured heights\n"

    /// A code block laid out 400 points wide, at its own height, with no
    /// window.
    @MainActor struct Shown {
        let host: NSView

        init(_ source: String, language: String = "swift") {
            let theme = MicaTheme(dark: false)
            let host = NSHostingView(rootView: CodeBlock(language: language, source: source)
                .frame(width: CodeBlockTests.width).environment(\.mica, theme).background(theme.surface))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            self.host = host
        }

        func find<View: NSView>(_ type: View.Type, in view: NSView? = nil) -> [View] {
            let view = view ?? host
            return ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { find(type, in: $0) }
        }

        /// The code's line fragments as shown: where each starts, in
        /// columns of its font, and the text it holds.
        func lines(_ code: CodeNSTextView) throws -> [(column: CGFloat, text: String)] {
            let manager = try #require(code.layoutManager)
            let container = try #require(code.textContainer)
            let font = try #require(code.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            let column = NSAttributedString(string: " ", attributes: [.font: font]).size().width
            manager.ensureLayout(for: container)
            var result: [(CGFloat, String)] = []
            manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { _, used, _, glyphs, _ in
                let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                result.append(((used.minX / column).rounded(), (code.string as NSString).substring(with: characters)))
            }
            return result
        }
    }

    /// Code fills the card inside its inset, its long line continues two
    /// columns past the line's indentation, and every line it lays out fits
    /// the height it's given. Nothing scrolls sideways.
    @Test func longCodeLinesWrapInsideTheCard() throws {
        let shown = Shown(Self.code)
        let code = try #require(shown.find(CodeNSTextView.self).first)
        #expect(code.frame.width == Self.width - 2 * Self.inset)
        #expect(shown.find(NSScrollView.self).isEmpty)
        let lines = try shown.lines(code)
        #expect(lines.count > 4)
        #expect(lines.first?.column == 0)
        #expect(lines.dropFirst(2).first?.column == 6)
        #expect(lines.map(\.text).joined() == Self.code)
        let manager = try #require(code.layoutManager)
        #expect(manager.usedRect(for: try #require(code.textContainer)).height <= code.frame.height)
    }

    /// A tree keeps its columns: its code is as wide as its longest line,
    /// in a scroll view, with each line on one row.
    @Test func boxDrawingScrollsSideways() throws {
        let shown = Shown(Self.tree, language: "")
        let code = try #require(shown.find(CodeNSTextView.self).first)
        #expect(code.frame.width > Self.width)
        #expect(shown.find(NSScrollView.self).count == 1)
        #expect(try shown.lines(code).map(\.text) == ["apps/macos\n", "├── CodeTextView.swift\n",
            "└── NativeTranscript.swift   the reused rows of the transcript and their measured heights\n"])
    }

    /// Box-drawing characters, from U+2500 to U+257F, keep a fence's
    /// columns; other text, arrows and block shading included, wraps.
    @Test(arguments: [("├── Sources", true), ("┌─┐\n│a│\n└─┘", true), ("╭╮", true), ("let a = 1", false),
                      ("a → b", false), ("░▒▓", false), ("", false)])
    func boxDrawingKeepsColumns(_ sample: (source: String, keeps: Bool)) {
        #expect(FenceWrapCard(position: "", language: "", source: sample.source).wrapsByDefault == !sample.keeps)
    }
}
