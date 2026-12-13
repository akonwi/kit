import Foundation
import KitPresentation
import KitTranscript

enum MessageText {
    static func plain(_ markdown: String) -> String {
        render(MarkdownContent(source: markdown, links: .kit).blocks)
    }
    private static func render(_ blocks: [MarkdownContent.Block]) -> String {
        blocks.map { block in
            switch block {
            case .paragraph(let value), .heading(_, let value): String(value.characters)
            case .code(_, let source): source.trimmingCharacters(in: .newlines)
            case .mermaid(let diagram): diagram.source.trimmingCharacters(in: .newlines)
            case .figure(let figure): figure.source.trimmingCharacters(in: .newlines)
            case .quote(let children): render(children)
            case .callout(let callout):
                ([callout.kind.label + (callout.title.isEmpty ? "" : " · " + callout.title)] + [render(callout.blocks)])
                    .filter { !$0.isEmpty }.joined(separator: "\n\n")
            case .list(let items): items.map { $0.marker + " " + render($0.blocks) }.joined(separator: "\n")
            case .table(let table): ([table.header] + table.rows).map { $0.map { String($0.characters) }.joined(separator: "\t") }.joined(separator: "\n")
            case .rule: "—"
            case .properties(let properties):
                properties.map { String($0.key.characters) + ": " + String($0.value.characters) }.joined(separator: "\n")
            }
        }.joined(separator: "\n\n")
    }
}
