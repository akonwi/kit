import Foundation
import KitMermaid
import KitPresentation
import KitTranscript
import SwiftUI
import Testing
@testable import Kit

struct MermaidPresentationTests {
    @Test func aClosedMermaidFenceIsDrawn() throws {
        let content = MarkdownContent(source: "The flow:\n\n```mermaid\nflowchart LR\nA --> B\n```\n", links: .kit)
        guard case .mermaid(let diagram) = content.blocks.last else {
            Issue.record("expected a diagram, got \(content.blocks)")
            return
        }
        #expect(diagram.source == "flowchart LR\nA --> B\n")
        guard case .success(.flowchart(let chart)) = diagram.graph else {
            Issue.record("expected a flowchart, got \(diagram.graph)")
            return
        }
        #expect(chart.direction == .right)
        #expect(chart.nodes.map(\.id) == ["A", "B"])
        #expect(chart.edges.map { [$0.from, $0.to] } == [[0, 1]])
    }

    @Test func aDiagramThatIsNotDrawnKeepsItsSourceAndReason() {
        let content = MarkdownContent(source: "```mermaid\nerDiagram\n  A ||--o{ B : has\n```\n", links: .kit)
        #expect(content.blocks == [.mermaid(MermaidDiagram(source: "erDiagram\n  A ||--o{ B : has\n"))])
        guard case .mermaid(let diagram) = content.blocks.first else { return }
        #expect(diagram.graph == .failure(NotDrawn(reason: "`erDiagram` diagrams aren't drawn yet")))
    }

    @Test func aStreamingDiagramShowsItsSourceUntilItsFenceCloses() {
        let streaming = MarkdownContent(source: "Here:\n\n```mermaid\nflowchart TD\nA --> B", links: .kit)
        #expect(streaming.blocks.last == .code("mermaid", "flowchart TD\nA --> B\n"))

        let inList = MarkdownContent(source: "- step\n  ```mermaid\n  flowchart TD\n  A --> B", links: .kit)
        #expect(inList.blocks == [.list([.init(marker: "•", blocks: [
            .paragraph(AttributedString("step")),
            .code("mermaid", "flowchart TD\nA --> B\n"),
        ])])])

        let inQuote = MarkdownContent(source: "> ```mermaid\n> flowchart TD\n> A", links: .kit)
        #expect(inQuote.blocks == [.quote([.code("mermaid", "flowchart TD\nA\n")])])

        // A later open fence leaves earlier, closed diagrams drawn.
        let later = MarkdownContent(source: "```mermaid\nflowchart TD\nA\n```\n\n```swift\nlet a", links: .kit)
        #expect(later.blocks == [.mermaid(MermaidDiagram(source: "flowchart TD\nA\n")), .code("swift", "let a\n")])
    }

    @Test func fencesCloseOnlyOnALongEnoughRunOfTheirOwnCharacter() {
        #expect(MarkdownContent.endsInsideFence("```mermaid\nA\n"))
        #expect(!MarkdownContent.endsInsideFence("```mermaid\nA\n```"))
        #expect(!MarkdownContent.endsInsideFence("````mermaid\nA\n`````\n"))
        #expect(MarkdownContent.endsInsideFence("````mermaid\nA\n```\n"))
        #expect(MarkdownContent.endsInsideFence("~~~mermaid\nA\n```\n"))
        #expect(MarkdownContent.endsInsideFence("```mermaid\r\nA\r\n```js\r\n"))
        #expect(!MarkdownContent.endsInsideFence("```mermaid\r\nA\r\n```\r\n"))
        #expect(!MarkdownContent.endsInsideFence("> ```mermaid\n> A\n> ```\n"))
        // A backtick fence's info string can't contain backticks.
        #expect(!MarkdownContent.endsInsideFence("``` a`b\n"))
    }

    @Test func copyingAsPlainTextKeepsADiagramsSource() {
        #expect(MessageText.plain("Flow:\n\n```mermaid\nflowchart TD\nA --> B\n```\n") == "Flow:\n\nflowchart TD\nA --> B")
    }
}
