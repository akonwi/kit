import KitFigures
import SwiftUI
import Testing
@testable import KitConversationUI

/// Kit/apple/flows/markdown, boards 04 to 06: each figure with its board's
/// content, in the card both apps put it in.
@MainActor
struct FigureTests {
    struct Sample: CustomTestStringConvertible, Sendable {
        let info: String
        let body: String
        var testDescription: String { String(info.prefix { $0 != " " }) }
    }

    nonisolated static let samples = [
        Sample(info: "stat title=\"Last hour\"", body: """
            - 1,280 Requests
                3 5 4 8 6 7 10
            - 38ms Median
                9 7 9 5 6 3 2
            - 99.8% Success
                3 5 4 8 6 7 10
            - 2 Retries
                9 7 9 5 6 3 2
            """),
        Sample(info: "bars title=\"Time per request\"", body: "- Upload: 12ms\n- **Server: 20ms**\n- Render: 6ms"),
        Sample(info: "meter title=\"Time budgets\"", body: "- Upload: 12 / 15\n- Server: 20 / 18\n- Render: 6 / 10"),
        Sample(info: "stack title=\"Response size\" scale=\"shared\"",
               body: "- Before: 40kb Text, 35kb Code, 25kb Media\n- After: 28kb Text, 24kb Code, 18kb Media"),
        Sample(info: "delta title=\"Request latency\" change=\"percent\" better=\"down\"",
               body: "- Median: 50ms → 38ms\n- p95: 80ms → 84ms"),
        Sample(info: "timeline title=\"Release dates\"",
               body: "- Apr 8: Report received\n- **Apr 9: Fix in review**\n- Apr 12: Release scheduled"),
        Sample(info: "steps title=\"Regression fix\"",
               body: "1. Reproduce the issue\n2. **Guard the second send**\n3. Run the full suite"),
        Sample(info: "checklist title=\"Before merging\"", body: """
            - [x] Write the test
            - [ ] Verify the fix
              - [x] Check macOS
              - [ ] **Check iPhone**
            - [ ] Update release notes
            """),
        Sample(info: "tree title=\"Changed files\"", body: """
            - Kit
              - Views
                - **Composer.swift** — changed
              - Tests
                - **SendTests.swift** — changed
            """),
        Sample(info: "compare title=\"Send policies\"", body: """
            | | **Guard** | Timer |
            | --- | --- | --- |
            | Blocks repeats | yes | no |
            | Keeps draft | yes | yes |
            | Delay | None | 300ms |
            """),
        Sample(info: "decision title=\"Double Return\" status=\"accepted\" date=\"Apr 9\"", body: """
            - **Guard** — One request at a time
            - *Timer* — Races on slow networks
            - Queue — Allows duplicate sends

            Revisit if we support parallel sends.
            """),
        Sample(info: "score title=\"Review\"", body: "- Reliability: 5/5\n- Clarity: 4/5\n- **Test coverage: 3.5/5**"),
        Sample(info: "spec title=\"Guard behaviour\"", body: """
            - Scope: One conversation
            - **Limit: One request in flight**
            - On failure: Keep the draft and let the user send it again.
            """)
    ]

    #if os(macOS)
    private static let width: CGFloat = 556, scale = 2
    #else
    private static let width: CGFloat = 370, scale = 3
    #endif

    private func card(_ sample: Sample) throws -> some View {
        let figure = try Figure.parse(info: sample.info, body: sample.body).get()
        return MarkdownFence(title: FigureView.title(of: figure), copy: {}) {
            FigureView(figure: figure).figureInsets()
        }
    }

    @Test(arguments: samples, [false, true])
    func drawsAsItsBoard(sample: Sample, dark: Bool) throws {
        let theme = markdownTheme(dark: dark)
        let image = try render(card(sample).background(theme.surface), name: "figure-\(sample.testDescription)",
                               width: Self.width, theme: theme)
        // A width between pixels rounds up.
        #expect(image.width - Int(Self.width) * Self.scale <= 1)
    }

    /// Long labels, numbers and notes, where a figure could push out of a
    /// card as narrow as one in a list.
    nonisolated static let crowded = [
        Sample(info: "stat", body: "- 12,400,000 Requests\n- 99.999% Success — across every region\n- 1 Retry"),
        Sample(info: "bars percent=\"total\"", body: "- A label much longer than its card: 12,400ms — cached\n- Render: 600ms"),
        Sample(info: "meter", body: "- A label much longer than its card: 12,400 / 15,000\n- Render: 6 / 10"),
        Sample(info: "stack", body: "- A label much longer than its card: 48kb Scripts, 22kb Styles, 30kb Images\n- Other: 4kb Scripts, 2kb Styles, 3kb Images"),
        Sample(info: "delta from=\"2025\" to=\"2026\" change=\"percent\"", body: "- A label much longer than its card: 8,200 → 12,400 — after the rewrite\n- p95: 80 → 84"),
        Sample(info: "timeline", body: "- The second week of April: The report arrived from three customers\n- **Now: A fix**"),
        Sample(info: "steps", body: "1. Reproduce the issue on a slow network with a delayed response\n2. **Guard the second send**\n\n   One request at a time, whatever the key repeat"),
        Sample(info: "tree", body: "- Kit\n  - Sources\n    - Views\n      - AVeryLongFileNameForAView.swift — changed"),
        Sample(info: "decision status=\"superseded\" date=\"the 9th of April\"", body: "- **A choice with a long name** — because only one request can be in flight\n- *Timer* — races"),
        Sample(info: "score", body: "- A label much longer than its card: 9.5/10\n- Clarity: 8/10"),
        Sample(info: "spec", body: "- A label much longer than its card: One conversation at a time\n- Limit: One")
    ]

    @Test(arguments: crowded)
    func staysInsideANarrowCard(sample: Sample) throws {
        let image = try render(card(sample), name: "crowded-\(sample.testDescription)", width: 280, theme: markdownTheme(dark: false))
        #expect(image.width - 280 * Self.scale <= 1)
    }
}
