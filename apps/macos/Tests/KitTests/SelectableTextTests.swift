import AppKit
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
}
