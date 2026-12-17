import AppKit
import SwiftUI
import Testing
@testable import Kit

/// Code is laid out by a TextKit 1 text view, not `Text`, but takes the
/// space `Text` took, wraps where `Text` wrapped, reads to accessibility as
/// `Text` read, and is coloured without being laid out again.
@MainActor struct CodeTextViewTests {
    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let line = "    let value12 = compute(\"page\", 304) // measure -> x != y && z >= 0"

    /// The size SwiftUI's `Text` gives the same code in the same font.
    func textSize(_ source: String, width: CGFloat? = nil) -> CGSize {
        let text = Text(source).font(Font(Self.font))
        let host = width.map { NSHostingView(rootView: AnyView(text.frame(width: $0, alignment: .leading).fixedSize(horizontal: false, vertical: true))) }
            ?? NSHostingView(rootView: AnyView(text.fixedSize()))
        return host.fittingSize
    }

    func codeSize(_ source: String, width: CGFloat? = nil) -> CGSize {
        let code = CodeTextView(source: source, font: Self.font, color: .textColor)
        let host = width.map { NSHostingView(rootView: AnyView(code.frame(width: $0, alignment: .leading).fixedSize(horizontal: false, vertical: true))) }
            ?? NSHostingView(rootView: AnyView(code.fixedSize()))
        return host.fittingSize
    }

    /// 1, 2, 20 and 80 lines, with and without a final line break, are as
    /// tall as `Text` made them: 15 pt a line in the 12 pt system mono font,
    /// a final line break adding a line.
    @Test(arguments: [(1, false, 15.0), (2, false, 30.0), (20, false, 300.0), (80, false, 1200.0), (3, true, 60.0)])
    func codeIsAsTallAsText(_ sample: (lines: Int, trailingBreak: Bool, height: Double)) {
        let source = Array(repeating: Self.line, count: sample.lines).joined(separator: "\n") + (sample.trailingBreak ? "\n" : "")
        let code = codeSize(source)
        #expect(Double(code.height) == sample.height)
        #expect(code == textSize(source))
    }

    /// Offered no width, as in a code block's horizontal scroll view, a long
    /// line stays one line; offered 200 pt, as beside a shell command's
    /// icon, it wraps into four lines there, as `Text` wraps it.
    @Test func codeWrapsOnlyWhereItIsOfferedAWidth() {
        let unwrapped = codeSize(Self.line)
        #expect(unwrapped.height == 15)
        #expect(unwrapped.width > 400)
        let wrapped = codeSize(Self.line, width: 200)
        #expect(wrapped.height == textSize(Self.line, width: 200).height)
        #expect(wrapped.height == 60)
    }

    /// SwiftUI measures code at widths it doesn't place it at; the shown
    /// code stays laid out at the width it's shown at: one line when shown
    /// unwrapped, four when shown at 200 pt.
    @Test func measuringAtAnotherWidthKeepsTheShownLayout() throws {
        let view = CodeNSTextView()
        view.show(Self.line, font: Self.font)
        let manager = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        func shownHeight() -> CGFloat {
            manager.ensureLayout(for: container)
            return manager.usedRect(for: container).height
        }
        let natural = view.size(fitting: nil)
        view.setFrameSize(natural)
        #expect(view.size(fitting: 200).height == 60)
        #expect(shownHeight() == 15)
        // Measured again, from the cache, it still shows one line.
        #expect(view.size(fitting: 200).height == 60)
        #expect(shownHeight() == 15)

        view.setFrameSize(NSSize(width: 200, height: 60))
        #expect(shownHeight() == 60)
        #expect(view.size(fitting: nil) == natural)
        #expect(shownHeight() == 60)
    }

    /// Kit's themes resolve code colours for light and dark; AppKit doesn't
    /// adapt them again.
    @Test func paintedColoursAreNotAdaptedForDarkAppearance() {
        #expect(CodeNSTextView().usesAdaptiveColorMappingForDarkAppearance == false)
    }

    /// Syntax colours and find marks are temporary attributes over the
    /// laid-out code: painting them keeps the layout, and the text's own
    /// attributes hold only its font.
    @Test func coloursArePaintedOverTheLayout() throws {
        let view = CodeNSTextView()
        let source = "let a = 1\nlet b = 2"
        view.show(source, font: Self.font)
        let size = view.size(fitting: nil)
        let manager = try #require(view.layoutManager)
        let glyphs = manager.numberOfGlyphs
        view.paint(color: .labelColor, overlays: [
            .init(range: NSRange(location: 0, length: 3), foreground: .systemPurple),
            .init(range: NSRange(location: 10, length: 3), foreground: .white, background: .systemBlue)
        ])
        #expect(manager.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) as? NSColor == .systemPurple)
        #expect(manager.temporaryAttribute(.foregroundColor, atCharacterIndex: 4, effectiveRange: nil) as? NSColor == .labelColor)
        #expect(manager.temporaryAttribute(.backgroundColor, atCharacterIndex: 11, effectiveRange: nil) as? NSColor == .systemBlue)
        #expect(manager.temporaryAttribute(.backgroundColor, atCharacterIndex: 4, effectiveRange: nil) == nil)
        #expect(view.textStorage?.attributes(at: 0, effectiveRange: nil).keys.sorted { $0.rawValue < $1.rawValue } == [.font])
        // Repainting with other colours leaves the earlier marks behind.
        view.paint(color: .labelColor, overlays: [])
        #expect(manager.temporaryAttribute(.backgroundColor, atCharacterIndex: 11, effectiveRange: nil) == nil)
        #expect(manager.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) as? NSColor == .labelColor)
        #expect(manager.numberOfGlyphs == glyphs)
        #expect(view.size(fitting: nil) == size)
    }

    /// New code's selection starts before it; the same code in another
    /// font, as after a typography change, keeps what's selected.
    @Test func aNewFontKeepsTheSelection() {
        let view = CodeNSTextView()
        view.show("let a = 1", font: Self.font)
        view.setSelectedRange(NSRange(location: 4, length: 1))
        view.show("let a = 1", font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular))
        #expect(view.selectedRange() == NSRange(location: 4, length: 1))
        view.show("let b = 2", font: Self.font)
        #expect(view.selectedRange() == NSRange(location: 0, length: 0))
    }

    /// Showing the same code again keeps its text storage, so its layout.
    @Test func theSameCodeIsNotLaidOutAgain() throws {
        let view = CodeNSTextView()
        view.show("let a = 1", font: Self.font)
        let storage = try #require(view.textStorage)
        var edits = 0
        let observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                              object: storage, queue: nil) { _ in edits += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        view.show("let a = 1", font: Self.font)
        #expect(edits == 0)
        view.show("let a = 2", font: Self.font)
        #expect(edits == 1)
    }

    /// Code reads to accessibility as SwiftUI's selectable `Text` did: as
    /// static text, its value the code, with its text-range attributes, and
    /// it's selectable but not a stop in the key view loop.
    @Test func codeReadsAsStaticText() throws {
        let view = CodeNSTextView()
        view.show("let a = 1\nlet b = 2", font: Self.font)
        #expect(view.accessibilityRole() == .staticText)
        #expect(view.accessibilityRoleDescription() == NSAccessibility.Role.staticText.description(with: nil))
        #expect(view.accessibilityValue() as? String == "let a = 1\nlet b = 2")
        #expect(view.accessibilityNumberOfCharacters() == 19)
        #expect(view.accessibilityLine(for: 12) == 1)
        #expect(view.accessibilityString(for: NSRange(location: 10, length: 3)) == "let")
        #expect(!view.isEditable)
        #expect(view.isSelectable)
        #expect(!view.canBecomeKeyView)
        #expect(!view.isAccessibilitySelectorAllowed(#selector(NSView.setAccessibilityFocused(_:))))
        #expect(view.isAccessibilitySelectorAllowed(#selector(NSView.accessibilityValue)))
        // As `Text`, it's enabled and its selection starts before the text.
        #expect(view.isAccessibilityEnabled())
        #expect(view.accessibilitySelectedTextRange() == NSRange(location: 0, length: 0))
    }

    /// Accessibility clients get the code's colours in its attributed
    /// string, as they got them from `Text`, though they're painted.
    @Test func accessibilityGetsThePaintedColours() throws {
        let view = CodeNSTextView()
        view.show("let a = 1", font: Self.font)
        view.paint(color: .labelColor, overlays: [.init(range: NSRange(location: 0, length: 3), foreground: .systemPurple,
                                                        background: .systemYellow)])
        let text = try #require(view.accessibilityAttributedString(for: NSRange(location: 0, length: 9)))
        func color(_ key: NSAttributedString.Key, at index: Int) -> CGColor? {
            text.attribute(key, at: index, effectiveRange: nil).map { $0 as! CGColor }
        }
        #expect(color(.accessibilityForegroundColor, at: 0) == NSColor.systemPurple.cgColor)
        #expect(color(.accessibilityBackgroundColor, at: 0) == NSColor.systemYellow.cgColor)
        #expect(color(.accessibilityForegroundColor, at: 4) == NSColor.labelColor.cgColor)
        #expect(color(.accessibilityBackgroundColor, at: 4) == nil)
    }

    // MARK: Hanging continuations

    /// The width of a column in the test font.
    static let column = NSAttributedString(string: " ", attributes: [.font: font]).size().width

    /// The code's line fragments when shown at `width`: where each starts,
    /// in columns, and the text it holds.
    func fragments(_ source: String, width: CGFloat, continuationIndent: Int? = 2) throws -> [(column: CGFloat, text: String)] {
        let view = CodeNSTextView()
        view.show(source, font: Self.font, continuationIndent: continuationIndent)
        view.setFrameSize(NSSize(width: width, height: view.size(fitting: width).height))
        let manager = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        manager.ensureLayout(for: container)
        var result: [(CGFloat, String)] = []
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { _, used, _, glyphs, _ in
            let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            result.append((used.minX / Self.column, (source as NSString).substring(with: characters)))
        }
        return result
    }

    /// A wrapped line continues two columns past its own indentation, so
    /// its rest doesn't read as a line of its own; the next line starts at
    /// its indentation as written.
    @Test func wrappedLinesContinueUnderTheirIndentation() throws {
        let source = "func f() {\n    let total = first + second + third + fourth + fifth\n    return total\n}"
        let lines = try fragments(source, width: 30 * Self.column)
        #expect(lines.map(\.column) == [0, 0, 6, 0, 0])
        #expect(lines.map(\.text) == ["func f() {\n", "    let total = first + second ", "+ third + fourth + fifth\n",
                                       "    return total\n", "}"])
    }

    /// A line indented past half the width continues at half the width, so
    /// deep code keeps room for its text.
    @Test func deepIndentationContinuesAtHalfTheWidth() throws {
        let source = String(repeating: " ", count: 16) + "alpha beta gamma delta"
        let lines = try fragments(source, width: 30 * Self.column)
        #expect(lines.map(\.column) == [0, 15])
        #expect(lines.map(\.text) == [String(repeating: " ", count: 16) + "alpha beta ", "gamma delta"])
    }

    /// A token longer than a line, such as a URL or a hash, breaks where the
    /// line runs out, and its continuations hang as other lines' do.
    @Test func aLongTokenBreaksWhereTheLineEnds() throws {
        let token = String(repeating: "0123456789", count: 5)
        let lines = try fragments(token, width: 20 * Self.column)
        #expect(lines.map(\.column) == [0, 2, 2])
        #expect(lines.map(\.text) == ["01234567890123456789", "012345678901234567", "890123456789"])
    }

    /// A tab-indented line continues past the tab stop it reaches.
    @Test func tabIndentationHangsFromItsTabStop() throws {
        let source = "\tvalue = alpha + beta + gamma + delta"
        let tab = (NSParagraphStyle.default.tabStops.first?.location ?? 28) / Self.column
        let lines = try fragments(source, width: 30 * Self.column)
        #expect(lines.map(\.column) == [0, tab + 2])
    }

    /// Hung code is the source as written: the text holds only the font,
    /// and it takes the whole width it wraps at.
    @Test func hangingLeavesTheTextAsWritten() throws {
        let view = CodeNSTextView()
        let source = "    let total = first + second + third + fourth + fifth"
        view.show(source, font: Self.font, continuationIndent: 2)
        #expect(view.string == source)
        #expect(view.textStorage?.attributes(at: 4, effectiveRange: nil).keys.sorted { $0.rawValue < $1.rawValue } == [.font])
        #expect(view.size(fitting: 30 * Self.column) == CGSize(width: 30 * Self.column, height: 30))
        #expect(view.size(fitting: nil).height == 15)
    }
}
