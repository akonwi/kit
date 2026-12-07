import AppKit
import KitClient
import SwiftUI
import Testing
@testable import Kit

@MainActor struct SubagentOutcomeMarkerTests {
    @Test func aSummaryShowsBoldAndRoutesTheLinkLabel() throws {
        let destination = "https://app.paper.design/file/example"
        let detail = try #require(SubagentOutcomeDetail(completed(
            "Updated only the **Expanded sidebar** frame in [Paper](\(destination)).")))
        let text = try #require(detail.markdown)
        #expect(String(text.characters) == "Updated only the Expanded sidebar frame in Paper.")
        let bold = try #require(text.runs.first { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        #expect(String(text[bold.range].characters) == "Expanded sidebar")
        let link = try #require(text.runs.first { $0.link != nil })
        #expect(String(text[link.range].characters) == "Paper")
        let url = try #require(link.link)
        #expect(url.absoluteString == destination)

        let engines = FakeBrowserEngines()
        let workspace = WorkspaceState(demo: false)
        workspace.makeBrowserEngine = engines.make
        OpenURLAction.transcript(workspace, beside: .conversation, sessionLink: nil, externally: { _ in false })(url)
        #expect(workspace.browser(workspace.selected)?.url == url)
    }

    @Test func aLongSummaryStaysInOneMarkerRowAndKeepsTheFullTooltip() throws {
        let first = "**Matched files:** " + String(repeating: "Long result text. ", count: 20)
        let source = "\r\n\(first)\r\nMore details in the next paragraph."
        let outcome = completed(source)
        let detail = try #require(SubagentOutcomeDetail(outcome))
        #expect(detail.line == first)
        #expect(detail.source == source)

        let host = NSHostingView(rootView: TranscriptMarkerRow(marker: .subagentOutcomes([outcome]), state: ToolDrawerState())
            .environment(\.mica, MicaTheme(dark: false)).frame(width: 200))
        #expect(host.fittingSize == CGSize(width: 200, height: 28))
    }

    @Test func reasonsStayLiteralAndOverrideTheSummary() throws {
        let reason = "Missing **output** at [path](https://example.com)\nTask log follows"
        let outcome = SubagentOutcome(kind: .task, agent: "designer", state: "failed", summary: "A result", error: reason)
        let detail = try #require(SubagentOutcomeDetail(outcome))
        #expect(detail.line == "Missing **output** at [path](https://example.com)")
        #expect(detail.source == reason)
        #expect(detail.markdown == nil)
    }

    @Test func plainAndNonProseSummariesRemainReadable() throws {
        let plain = try #require(SubagentOutcomeDetail(completed("Nothing changed.")))
        let paragraph = try #require(plain.markdown)
        #expect(String(paragraph.characters) == "Nothing changed.")
        let nonProse = try #require(SubagentOutcomeDetail(completed("```swift\ncode\n```")))
        #expect(nonProse.line == "```swift")
        #expect(nonProse.markdown == nil)
        #expect(SubagentOutcomeDetail(completed("\n")) == nil)
    }

    @Test func unsupportedSchemesDoNotBecomeLinks() throws {
        let detail = try #require(SubagentOutcomeDetail(completed("See [example](javascript:alert%281%29).")))
        let text = try #require(detail.markdown)
        #expect(String(text.characters) == "See example.")
        #expect(!detail.hasLinks)
    }

    private func completed(_ summary: String) -> SubagentOutcome {
        SubagentOutcome(kind: .task, agent: "designer", state: "completed", summary: summary)
    }
}
