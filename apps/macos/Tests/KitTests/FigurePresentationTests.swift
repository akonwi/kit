import Foundation
import KitFigures
import KitPresentation
import KitTranscript
import Testing
@testable import Kit

struct FigurePresentationTests {
    @Test func aClosedFigureFenceIsParsedFromItsWholeInfoString() throws {
        let content = MarkdownContent(source: "Routes:\n\n```bars title=\"Routes\"\n- /docs: 12,400\n- **/plot: 860**\n```\n", links: .kit)
        guard case .figure(let block) = content.blocks.last else {
            Issue.record("expected a figure, got \(content.blocks)")
            return
        }
        #expect(block.name == "bars")
        #expect(block.fenced == "```bars title=\"Routes\"\n- /docs: 12,400\n- **/plot: 860**\n```")
        let figure = try block.figure.get()
        #expect(figure.title == "Routes")
        #expect(figure.items.map(\.label) == ["/docs", "/plot"])
        #expect(figure.items.map(\.scale) == [1000, 69])
        #expect(figure.items.map(\.accent) == [false, true])
    }

    @Test func aFigureThatIsNotDrawnKeepsItsSourceAndReason() throws {
        let content = MarkdownContent(source: "```bars sort=\"desc\"\n- a: 1\n```\n", links: .kit)
        guard case .figure(let block) = content.blocks.first else {
            Issue.record("expected a figure, got \(content.blocks)")
            return
        }
        #expect(block.figure == .failure(KitFigures.NotDrawn("`bars` has no `sort` attribute")))
    }

    /// The terminal client decodes the info string the same way
    /// (`apps/cli/tui/markdown/parser.ard`), so both read the same
    /// attributes.
    @Test(arguments: [
        ("```bars title=\"R&amp;D\"\n- a: 1\n```", "bars title=\"R&D\""),
        ("```bars title=\"&quot;x&quot;\"\n- a: 1\n```", "bars title=\"\"x\"\""),
        ("```bars title=\"&#35;1 &#x41;\"\n- a: 1\n```", "bars title=\"#1 A\""),
        ("```bars title=\"&amp;#35;\"\n- a: 1\n```", "bars title=\"&#35;\""),
        ("```bars title=\"a\\_b \\q\"\n- a: 1\n```", "bars title=\"a_b \\q\""),
        ("```bars title=\"&nosuch; & x\"\n- a: 1\n```", "bars title=\"&nosuch; & x\""),
    ])
    func aFiguresInfoStringIsDecodedAsCommonMarkDoes(source: String, info: String) {
        guard case .figure(let block) = MarkdownContent(source: source, links: .kit).blocks.first else {
            Issue.record("expected a figure from \(source)")
            return
        }
        #expect(block.info == info)
    }

    @Test func aStreamingFigureShowsItsSourceUntilItsFenceCloses() {
        #expect(MarkdownContent(source: "```stat\n- 12 open", links: .kit).blocks == [.code("stat", "- 12 open\n")])
    }

    @Test func otherFencesKeepTheirFirstWordAsTheirLanguage() {
        #expect(MarkdownContent(source: "```python file=\"a.py\"\nx = 1\n```", links: .kit).blocks == [.code("python", "x = 1\n")])
        #expect(MarkdownContent(source: "```plot\n- a\n```", links: .kit).blocks == [.code("plot", "- a\n")])
        guard case .mermaid = MarkdownContent(source: "```mermaid title=\"Flow\"\nflowchart LR\nA --> B\n```", links: .kit).blocks.first else {
            Issue.record("a Mermaid fence with more after its language is still a diagram")
            return
        }
    }

    @Test func githubAlertsBecomeCalloutsWithoutTheirMarker() {
        #expect(MarkdownContent(source: "> [!WARNING] Breaking change\n> Edit the **source**.", links: .kit).blocks == [
            .callout(Callout(kind: .warning, title: "Breaking change", blocks: [
                .paragraph(AttributedString("Edit the ") + bold("source") + AttributedString(".")),
            ])),
        ])
        #expect(MarkdownContent(source: "> [!tip]\n>\n> - first", links: .kit).blocks == [
            .callout(Callout(kind: .tip, title: "", blocks: [.list([.init(marker: "•", blocks: [.paragraph(AttributedString("first"))])])])),
        ])
        #expect(MarkdownContent(source: "> [!NOTE]", links: .kit).blocks == [.callout(Callout(kind: .note, title: "", blocks: []))])
    }

    @Test func otherQuotesStayQuotes() {
        #expect(MarkdownContent(source: "> [!TODO]\n> not an alert", links: .kit).blocks == [
            .quote([.paragraph(AttributedString("[!TODO] not an alert"))]),
        ])
        #expect(MarkdownContent(source: "> body\n> [!NOTE]", links: .kit).blocks == [
            .quote([.paragraph(AttributedString("body [!NOTE]"))]),
        ])
    }

    @Test func calloutsReadAsPlainTextWithTheirKind() {
        #expect(MessageText.plain("> [!CAUTION] Careful\n> Removing a kind breaks transcripts.") ==
            "Caution · Careful\n\nRemoving a kind breaks transcripts.")
    }

    private func bold(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        value.inlinePresentationIntent = .stronglyEmphasized
        return value
    }
}
