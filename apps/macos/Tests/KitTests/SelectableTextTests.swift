import AppKit
import KitTranscript
import SwiftUI
import Testing
@testable import Kit

@MainActor struct SelectableTextTests {
    @Test func runsKeepTheirFontsColoursLinksAndUnderlines() throws {
        var value = AttributedString("plain ")
        var link = AttributedString("link")
        link.link = URL(string: "https://example.com")!
        link.foregroundColor = .red
        link.underlineStyle = Text.LineStyle(pattern: .solid)
        var code = AttributedString("code")
        code.inlinePresentationIntent = .code
        code.backgroundColor = .blue
        value += link
        value += code

        let font = NSFont.systemFont(ofSize: 14)
        let codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let text = SelectableText.attributedString(value, color: .black, font: font, codeFont: codeFont)

        #expect(text.string == "plain linkcode")
        let plain = text.attributes(at: 0, effectiveRange: nil)
        #expect(plain[.font] as? NSFont == font)
        #expect(plain[.foregroundColor] as? NSColor == .black)

        let linkAt = (text.string as NSString).range(of: "link").location
        let linkAttributes = text.attributes(at: linkAt, effectiveRange: nil)
        #expect(linkAttributes[.link] as? URL == URL(string: "https://example.com")!)
        #expect(linkAttributes[.underlineStyle] as? Int == NSUnderlineStyle.single.rawValue)
        #expect(linkAttributes[.foregroundColor] != nil)

        let codeAt = (text.string as NSString).range(of: "code").location
        let codeAttributes = text.attributes(at: codeAt, effectiveRange: nil)
        #expect(codeAttributes[.font] as? NSFont == codeFont)
        #expect(codeAttributes[.backgroundColor] != nil)
    }

    @Test func emphasisSetsEachRunsFaceAndStrike() throws {
        let content = MarkdownContent(source: "Plain **bold** *italic* ***both*** ~~gone~~ **`code`**", links: .kit)
        guard case .paragraph(let value) = content.blocks.first else { Issue.record("Expected a paragraph"); return }
        let text = SelectableText.attributedString(
            value, color: .black, font: .systemFont(ofSize: 14),
            codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular))
        func attributes(_ word: String) -> [NSAttributedString.Key: Any] {
            text.attributes(at: (text.string as NSString).range(of: word).location, effectiveRange: nil)
        }
        func traits(_ word: String) throws -> NSFontDescriptor.SymbolicTraits {
            try #require(attributes(word)[.font] as? NSFont).fontDescriptor.symbolicTraits.intersection([.bold, .italic, .monoSpace])
        }
        #expect(text.string == "Plain bold italic both gone code")
        #expect(try traits("Plain") == [])
        #expect(try traits("bold") == .bold)
        #expect(try traits("italic") == .italic)
        #expect(try traits("both") == [.bold, .italic])
        #expect(try traits("code") == [.bold, .monoSpace])
        #expect(attributes("gone")[.strikethroughStyle] as? Int == NSUnderlineStyle.single.rawValue)
        #expect(attributes("Plain")[.strikethroughStyle] == nil)
    }

    /// What a view asks of its Markdown reaches the text on screen.
    @Test func markdownTextTakesItsViewsStyle() async throws {
        let theme = MicaTheme(dark: false)
        func fields(_ view: some View) async throws -> [NSTextField] {
            let host = NSHostingView(rootView: view.frame(width: 400).environment(\.mica, theme))
            let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 400, height: 300))
            window.contentView = host; window.orderFront(nil)
            defer { window.close() }
            func all(_ view: NSView) -> [NSTextField] { (view as? SelectableText.Field).map { [$0] } ?? view.subviews.flatMap(all) }
            try await eventually { host.layoutSubtreeIfNeeded(); return !all(host).isEmpty }
            return all(host)
        }
        func style(_ field: NSTextField) throws -> (font: NSFont, color: NSColor?, alignment: NSTextAlignment) {
            let attributes = field.attributedStringValue.attributes(at: 0, effectiveRange: nil)
            return (try #require(attributes[.font] as? NSFont), attributes[.foregroundColor] as? NSColor,
                    try #require(attributes[.paragraphStyle] as? NSParagraphStyle).alignment)
        }
        let small = try style(try #require(await fields(MarkdownView(source: "Detail", size: 12)
            .environment(\.markdownTextStyle, MarkdownTextStyle(italic: true, color: .red))).first))
        #expect(small.font.pointSize == 12)
        #expect(small.font.fontDescriptor.symbolicTraits.contains(.italic))
        #expect(small.color == .red)

        let table = try await fields(MarkdownView(source: "| Name | Count |\n| :-- | --: |\n| Kit | 2 |"))
        let cells = try Dictionary(uniqueKeysWithValues: table.map { ($0.stringValue, try style($0)) })
        #expect(cells["Name"]?.font.fontDescriptor.symbolicTraits.contains(.bold) == true)
        #expect(cells["Kit"]?.font.fontDescriptor.symbolicTraits.contains(.bold) == false)
        #expect(cells["Name"]?.alignment == .left && cells["Kit"]?.alignment == .left)
        #expect(cells["Count"]?.alignment == .right && cells["2"]?.alignment == .right)
    }
}
