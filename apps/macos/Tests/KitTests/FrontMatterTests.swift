import Foundation
import KitPresentation
import KitTranscript
import Testing
@testable import Kit

/// The Apple clients read each shared front matter fixture exactly as the
/// terminal client's reader in `apps/cli/tui/markdown/front_matter.ard`
/// does. The fixtures' `.txt` records are written by that reader: from
/// `apps/cli`, `KIT_UPDATE_FRONT_MATTER_FIXTURES=1 ard test
/// test/front_matter_test.ard`.
struct FrontMatterFixtureTests {
    /// `testdata/markdown-front-matter` at the repository root, five levels
    /// above this file.
    static let directory = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
        url.deletingLastPathComponent()
    }.appendingPathComponent("testdata/markdown-front-matter")

    static var names: [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return files.filter { $0.hasSuffix(".md") }.map { String($0.dropLast(3)) }.sorted()
    }

    @Test func fixturesArePresent() {
        #expect(Self.names.count >= 18)
    }

    @Test(arguments: names) func readsLikeTheReference(_ name: String) throws {
        let source = try String(contentsOf: Self.directory.appendingPathComponent("\(name).md"), encoding: .utf8)
        let expected = try String(contentsOf: Self.directory.appendingPathComponent("\(name).txt"), encoding: .utf8)
        #expect(Self.record(source) == expected, "\(name)")
    }

    /// What `MarkdownContent(file:)` shows of source's front matter, in the
    /// reference's record: `none`, `empty lines 1-N`, `source lines 1-N`, or
    /// `properties lines 1-N` and each property as `key <name> <kind>` with
    /// its value's lines, or a list's items, after `| `; then the kind and
    /// lines of each block after it.
    static func record(_ source: String) -> String {
        let content = MarkdownContent(file: source, links: .kit)
        var blocks = Array(zip(content.blocks, content.lines))
        var record = ""
        let matter = FrontMatter.read(source)
        let lines = "lines 1-\(matter?.endLine ?? 0)"
        switch matter?.kind {
        case nil: record += "none\n"
        case .empty: record += "empty \(lines)\n"
        case .source:
            guard case .code("yaml", let code)? = blocks.first?.0, code == matter!.source + "\n",
                  blocks.first?.1 == 1...matter!.endLine else { return "front matter source isn't the first block\n" }
            record += "source \(lines)\n"
            blocks.removeFirst()
        case .properties(let properties):
            guard case .properties(let shown)? = blocks.first?.0, blocks.first?.1 == 1...matter!.endLine,
                  shown.map({ String($0.value.characters) }) == properties.map(\.value.shown) else {
                return "front matter isn't the first block\n"
            }
            record += "properties \(lines)\n"
            for property in properties {
                let (kind, values): (String, [String]) = switch property.value {
                case .text(let text): ("text", text.components(separatedBy: "\n"))
                case .list(let items): ("list", items)
                case .raw(let text): ("raw", text.components(separatedBy: "\n"))
                }
                record += "key \(property.key) \(kind)\n"
                for value in values {
                    var line = "| " + value
                    while line.hasSuffix(" ") { line.removeLast() }
                    record += line + "\n"
                }
            }
            blocks.removeFirst()
        }
        for (block, range) in blocks {
            let kind = switch block {
            case .paragraph: "paragraph"
            case .heading: "heading"
            case .code, .mermaid, .figure: "code"
            case .quote, .callout: "quote"
            case .rule: "rule"
            case .table: "table"
            case .list: "list"
            case .properties: "front matter"
            }
            record += "block \(kind) lines \(range?.lowerBound ?? 0)-\(range?.upperBound ?? 0)\n"
        }
        return record
    }
}

/// A file's front matter in its preview: the rows it makes, where comments
/// and links land, and what find searches.
struct FrontMatterPreviewTests {
    static let source = "---\ntitle: Plan\ntags: [one, two]\nauthor:\n  name: Ada\n---\n# Plan\n\nShip it.\n"

    @Test func aMessageOpeningWithAFenceStaysMarkdown() {
        #expect(MarkdownContent(source: "---\ntitle: Plan\n---\n\nBody.", links: .kit).blocks == [
            .rule, .heading(2, AttributedString("title: Plan")), .paragraph(AttributedString("Body.")),
        ])
    }

    @Test func theFrontMatterIsTheFirstRowOverItsLines() {
        let rows = MarkdownDocumentRow.rows(MarkdownContent(file: Self.source, links: .kit))
        #expect(rows.map(\.content) == [
            .block(.properties([
                MarkdownContent.Property(key: AttributedString("title"), value: AttributedString("Plan"), raw: false),
                MarkdownContent.Property(key: AttributedString("tags"), value: AttributedString("one, two"), raw: false),
                MarkdownContent.Property(key: AttributedString("author"), value: AttributedString("name: Ada"), raw: true),
            ])),
            .block(.heading(1, AttributedString("Plan"))),
            .block(.paragraph(AttributedString("Ship it."))),
        ])
        #expect(rows.map(\.lines) == [1...6, 7...7, 9...9])
    }

    @Test func aCommentOnTheLineAfterTheFenceStaysWithItsBlock() {
        let rows = MarkdownDocumentRow.rows(MarkdownContent(file: Self.source, links: .kit))
        #expect(MarkdownDocumentRow.row(of: 7, in: rows) == 1)
        #expect(MarkdownDocumentRow.row(of: 6, in: rows) == 0)
        #expect(MarkdownDocumentRow.row(of: 2, in: rows) == 0)
        #expect(MarkdownDocumentRow.rows(showing: FileLineRange(start: 3, end: 3)!, in: rows) == [0])
    }

    @Test func findSearchesTheKeysAndValues() {
        let rows = MarkdownDocumentRow.rows(MarkdownContent(file: Self.source, links: .kit))
        #expect(MarkdownFind.pieces(of: rows[0]) == ["title", "Plan", "tags", "one, two", "author", "name: Ada"])
        let marked = MarkdownFind.marked(rows[0], marks: [3: [(0..<3, .current)]]).row
        guard case .block(.properties(let properties)) = marked.content else {
            Issue.record("the front matter row")
            return
        }
        // The fourth piece is the tags' value; its first word is marked.
        #expect(properties[1].value.runs.map { String(properties[1].value[$0.range].characters) } == ["one", ", two"])
        #expect(properties[1].value.runs.map { $0[FindMarkAttribute.self] } == [.current, nil])
        #expect(properties[0].value.runs.map { $0[FindMarkAttribute.self] } == [nil])
    }

    /// Keys take the widest key's width, up to a third of the width inside
    /// the padding; values take the rest and wrap; rules separate the rows.
    @Test func theKeyColumnIsTheWidestKeyUpToAThird() {
        let narrow = MarkdownPropertiesLayout.rows(width: 400, keys: [30, 52], values: [120, 900], rule: 1) { row, key, _ in
            key ? 16 : (row == 1 ? 48 : 16)
        }
        #expect(narrow.rows == [
            .init(key: CGRect(x: 12, y: 7, width: 52, height: 16), value: CGRect(x: 76, y: 7, width: 312, height: 16),
                  rule: CGRect(x: 0, y: 30, width: 400, height: 1)),
            .init(key: CGRect(x: 12, y: 38, width: 52, height: 16), value: CGRect(x: 76, y: 38, width: 312, height: 48)),
        ])
        #expect(narrow.size == CGSize(width: 400, height: 93))
        let capped = MarkdownPropertiesLayout.rows(width: 336, keys: [240], values: [40], rule: 1) { _, _, _ in 16 }
        #expect(capped.rows.map(\.key.width) == [100])
        #expect(capped.rows.map(\.value) == [CGRect(x: 124, y: 7, width: 200, height: 16)])
    }
}
