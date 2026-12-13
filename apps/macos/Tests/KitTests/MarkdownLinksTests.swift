import Foundation
import KitPresentation
import KitTranscript
import Testing
@testable import Kit

/// `MarkdownContent` links web and mail addresses itself and everything else
/// through the `MarkdownLinks` it is given, in every way it reads Markdown.
@MainActor
struct MarkdownLinksTests {
    static let body = "See `/tmp/a.go`, [b](src/b.go#L7), [page](file:///tmp/p.html), #[session:ses_a], "
        + "[mail](mailto:me@example.com) and https://example.com."
    static let file = "---\ntitle: Plan\n---\n\n" + body
    static let callout = "> [!NOTE]\n> " + body

    /// Each linked run's text and its link.
    static let kitLinks: [(String, URL)] = [
        ("/tmp/a.go", FilePaths.link("/tmp/a.go")!),
        ("b", FilePaths.link("src/b.go", lines: FileLineRange(start: 7))!),
        ("page", URL(string: "file:///tmp/p.html")!),
        ("#[session:ses_a]", SessionMentions.link("ses_a")!),
        ("mail", URL(string: "mailto:me@example.com")!),
        ("https://example.com", URL(string: "https://example.com")!)
    ]
    static let webLinks: [(String, URL)] = [
        ("mail", URL(string: "mailto:me@example.com")!),
        ("https://example.com", URL(string: "https://example.com")!)
    ]

    static let shown = "See /tmp/a.go, b, page, #[session:ses_a], mail and https://example.com."

    private static func links(_ block: MarkdownContent.Block?) -> [(String, URL)]? {
        let text: AttributedString
        switch block {
        case .paragraph(let value)?: text = value
        case .callout(let callout)?:
            guard case .paragraph(let value)? = callout.blocks.first else { return nil }
            text = value
        default: return nil
        }
        guard String(text.characters) == shown else { return nil }
        return text.runs[\.link].compactMap { url, range in url.map { (String(text[range].characters), $0) } }
    }

    private static func same(_ found: [(String, URL)]?, _ expected: [(String, URL)]) -> Bool {
        guard let found else { return false }
        return found.map(\.0) == expected.map(\.0) && found.map(\.1) == expected.map(\.1)
    }

    @Test(arguments: [true, false])
    func everyReadingLinksWhatItsLinksSay(kit: Bool) {
        let links: MarkdownLinks = kit ? .kit : .web
        let expected = kit ? Self.kitLinks : Self.webLinks
        #expect(Self.same(Self.links(MarkdownContent(source: Self.body, links: links).blocks.first), expected))
        #expect(Self.same(Self.links(MarkdownContent(source: Self.callout, links: links).blocks.first), expected))
        // The body after front matter is read with the same links.
        let file = MarkdownContent(file: Self.file, links: links).blocks
        guard case .properties = file.first else { Issue.record("no front matter"); return }
        #expect(Self.same(Self.links(file.dropFirst().first), expected))
    }

    @Test func eachCacheReadsWithItsOwnLinks() {
        let web = MarkdownContentCache(links: .web)
        // Read twice: the second comes from the cache.
        for _ in 0..<2 {
            #expect(Self.same(Self.links(MarkdownContentCache.kit.content(for: Self.body).blocks.first), Self.kitLinks))
            #expect(Self.same(Self.links(web.content(for: Self.body).blocks.first), Self.webLinks))
            #expect(Self.same(Self.links(MarkdownContentCache.kit.content(forFile: Self.file).blocks.dropFirst().first),
                              Self.kitLinks))
            #expect(Self.same(Self.links(web.content(forFile: Self.file).blocks.dropFirst().first), Self.webLinks))
        }
    }
}
