import Foundation
import KitPresentation
import KitTranscript
import SwiftUI
import Testing
@testable import Kit

/// A Markdown file's front matter in the file preview: the block it makes,
/// what find searches and marks in it, and the card's geometry.
@MainActor
struct FrontMatterPreviewTests {
    static let source = "---\ntitle: Plan\ntags: [one, two]\nauthor:\n  name: Ada\n---\n# Plan\n\nShip it.\n"

    @Test func theFrontMatterIsTheFirstBlock() {
        #expect(MarkdownContentCache.kit.content(forFile: Self.source).blocks == [
            .properties([
                MarkdownContent.Property(key: AttributedString("title"), value: AttributedString("Plan"), raw: false),
                MarkdownContent.Property(key: AttributedString("tags"), value: AttributedString("one, two"), raw: false),
                MarkdownContent.Property(key: AttributedString("author"), value: AttributedString("name: Ada"), raw: true),
            ]),
            .heading(1, AttributedString("Plan")),
            .paragraph(AttributedString("Ship it.")),
        ])
    }

    @Test func aMessageOpeningWithAFenceStaysMarkdown() {
        #expect(MarkdownContentCache.kit.content(for: "---\ntitle: Plan\n---\n\nBody.").blocks == [
            .rule, .heading(2, AttributedString("title: Plan")), .paragraph(AttributedString("Body.")),
        ])
    }

    @Test func findSearchesAndMarksTheKeysAndValues() {
        let blocks = MarkdownContentCache.kit.content(forFile: Self.source).blocks
        let found = MarkdownFind.pieces(blocks)
        #expect(found.pieces == ["title", "Plan", "tags", "one, two", "author", "name: Ada", "Plan", "Ship it."])
        #expect(found.starts == [0, 6, 7, 8])
        var next = 0
        var code: [String: [FindMark]] = [:]
        let marked = MarkdownFind.marked(blocks[0], marks: { $0 == 3 ? [FindMark(range: 0..<3, current: true)] : [] },
                                         next: &next, code: &code)
        #expect(next == 6)
        guard case .properties(let properties) = marked else {
            Issue.record("the front matter block")
            return
        }
        #expect(properties[1].value.runs.map { String(properties[1].value[$0.range].characters) } == ["one", ", two"])
        #expect(properties[0].value == AttributedString("Plan"))
    }

    /// Keys take the widest key's width, up to a third of the width inside
    /// the padding; values take the rest and wrap; hairlines separate rows.
    @Test func theKeyColumnIsTheWidestKeyUpToAThird() {
        let card = PropertiesLayout.rows(width: 362, keys: [30, 56], values: [90, 700], rule: 0.5) { row, key, _ in
            key ? 18 : (row == 1 ? 63 : 18)
        }
        #expect(card.rows == [
            .init(key: CGRect(x: 12, y: 8, width: 56, height: 18), value: CGRect(x: 80, y: 8, width: 270, height: 18),
                  rule: CGRect(x: 0, y: 34, width: 362, height: 0.5)),
            .init(key: CGRect(x: 12, y: 42.5, width: 56, height: 18), value: CGRect(x: 80, y: 42.5, width: 270, height: 63)),
        ])
        #expect(card.size == CGSize(width: 362, height: 113.5))
        let capped = PropertiesLayout.rows(width: 336, keys: [240], values: [40], rule: 0.5) { _, _, _ in 18 }
        #expect(capped.rows.map(\.key.width) == [100])
    }
}
