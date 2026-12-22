enum StreamingExample: String, CaseIterable, Hashable {
    case prose = "Prose"
    case formatting = "Formatting & links"
    case lists = "Lists & tasks"
    case tables = "Tables"
    case callouts = "Quotes & callouts"
    case code = "Code & diff"
    case diagrams = "Diagrams"
    case figures = "Kit figures"
    case stress = "Long response"
    case mixed = "Mixed response"
    case custom = "Custom"

    var source: String {
        switch self {
        case .prose:
            return """
            ## What changed

            I found the delay in the transcript. Every time a new phrase arrived, the app measured the entire answer again, including paragraphs you had already read.

            The fix keeps those paragraphs in place. Only **the newest text** needs a fresh measurement, so you can keep reading the first sentence while the rest of the answer arrives.

            ## How I checked it

            I ran `swift test` and replayed the same reply at two window sizes. The narrow window wrapped earlier, but the line I was reading stayed in view.

            The last check was a burst of text just before completion. Instead of filling the window in one step, the remaining words now appear *a phrase at a time*.
            """
        case .formatting:
            return """
            # A small release

            The **important change** is ready; the *optional cleanup* can wait. Read the [release notes](https://example.com/releases) or inspect `Renderer.layout()` before shipping.

            A ~~temporary workaround~~ is no longer needed. Escaped characters such as \\* and Unicode — café, 日本語, 👋 — should remain readable.

            ---

            ### Next up

            Review the [accessibility guide](https://example.com/accessibility) with the team.
            """
        case .lists:
            return """
            ## Release checklist

            1. Review the change.
               - Check the narrow layout.
               - Check keyboard navigation.
            2. Publish the notes.
            3. Watch the rollout.

            - [x] Run the focused checks
            - [ ] Ask for a second review
            - [ ] Publish the release
            """
        case .tables:
            return """
            ## Rollout

            | Environment | Version | Status |
            | --- | --- | --- |
            | Preview | 1.4 | Ready |
            | Staging | 1.4 | In review |
            | Production | 1.3 | Current |

            The staging build is the next candidate for promotion.
            """
        case .callouts:
            return """
            > A good preview makes the next decision easier.
            >
            > It should leave enough context to understand the result.

            > [!NOTE]
            > The preview uses local fixture data.

            > [!TIP] Review in context
            > Try the same content at a narrow width.

            > [!IMPORTANT]
            > Keep the current session open while reviewing.

            > [!WARNING]
            > A long response can extend beyond the viewport.

            > [!CAUTION]
            > Check the destination before publishing.
            """
        case .code:
            return """
            ## Implementation

            The renderer keeps the previous content and appends a new phrase:

            ```swift
            let next = draft + phrase
            render(next)
            ```

            ```diff
            --- a/Renderer.swift
            +++ b/Renderer.swift
            @@ -1,2 +1,2 @@
            -render(fullResponse)
            +render(nextPhrase)
             updateViewport()
            ```
            """
        case .diagrams:
            return """
            ## Delivery path

            ```mermaid
            flowchart LR
                A[Receive phrase] --> B[Update draft]
                B --> C[Render transcript]
                C --> D[Keep place]
            ```

            ```mermaid
            sequenceDiagram
                participant Server
                participant Client
                Server->>Client: Draft delta
                Client->>Client: Update transcript
                Server->>Client: Complete
            ```
            """
        case .figures:
            return """
            ## Project snapshot

            ```stat title="This week"
            - 120 reviews — across the team
            - 18 shipped
            ```

            ```bars title="Requests"
            - Docs: 120
            - Preview: 80
            - Support: 30
            ```

            ```meter title="Coverage"
            75% — of planned checks
            ```

            ```timeline title="Rollout"
            - Monday: Preview ready
            - **Tuesday: Team review**
            - Friday: Release
            ```

            ```steps title="Publish"
            1. Review the draft
            2. **Approve the release**
            3. Publish the notes
            ```

            ```checklist title="Readiness"
            - [x] Review the layout
            - [ ] **Check accessibility**
            - [ ] Publish the notes
            ```

            ```decision title="Preview" status="accepted"
            - **Local fixture** — repeatable data
            - Shared server — useful for integration
            ```

            ```delta title="Response time" from="Before" to="After" change="percent" better="down"
            - Layout: 120ms → 45ms
            - Render: 60ms → 40ms
            ```

            ```spec title="Preview settings"
            - Width: 990 points
            - Delivery: Steady
            ```

            ```tree title="Project"
            - Sources
              - Models
                - **StreamingPlayer.swift** — updated
              - Views
            ```

            ```compare title="Environments"
            | | Local | **Staging** |
            | --- | --- | --- |
            | Repeatable | yes | yes |
            | Shared | no | yes |
            ```

            ```score title="Review"
            - Readability: 4/5
            - Accessibility: 5/5
            - **Documentation: 3/5**
            ```

            ```stack title="Transfer" scale="shared"
            - Preview: 40kb code, 20kb assets
            - Release: 30kb code, 10kb assets
            ```
            """
        case .stress:
            return (1...24).map { index in
                "Paragraph \(index). The transcript keeps earlier sentences readable as new phrases arrive. This deliberately long passage wraps across the available width and gives the reader time to follow the response without losing their place."
            }.joined(separator: "\n\n")
        case .mixed:
            return """
            ## Review summary

            The preview is **ready for review**. The [release notes](https://example.com/releases) explain the change, and `render()` handles the newest phrase.

            > [!NOTE]
            > This example uses fixture data.

            - Check the first paragraph while text arrives.
            - Review the final code block.

            | Check | Result |
            | --- | --- |
            | Layout | Ready |
            | Keyboard | In review |

            ```mermaid
            flowchart LR
                Draft --> Render --> Review
            ```

            ```swift
            let previewReady = true
            ```
            """
        case .custom:
            return ""
        }
    }
}
