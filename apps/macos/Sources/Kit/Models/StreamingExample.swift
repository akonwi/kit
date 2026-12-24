#if DEBUG || KIT_STREAMING_PLAYGROUND
enum StreamingExample: String, CaseIterable, Hashable {
    case prose = "Prose"
    case formatting = "Formatting & links"
    case kitLinks = "Kit links"
    case imagesHTML = "Images & HTML fallback"
    case nestedFormatting = "Nested formatting"
    case lists = "Lists & tasks"
    case tables = "Tables"
    case tableAlignment = "Table alignment & wrapping"
    case callouts = "Quotes & callouts"
    case code = "Code & diff"
    case codeWrapping = "Code wrapping & box drawing"
    case unfinished = "Unfinished input"
    case diagrams = "Diagrams"
    case modelDiagrams = "Class & ER diagrams"
    case planningDiagrams = "Mindmap & pie diagrams"
    case scheduleDiagrams = "Gantt & timeline diagrams"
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
        case .kitLinks:
            return """
            ## Links in context

            Open `/tmp/a.go`, inspect [the renderer](src/b.go#L7), or view [a local page](file:///tmp/p.html).
            Follow up in #[session:ses_a], email [the team](mailto:me@example.com), or visit https://example.com.

            These fixture paths and the session mention are examples; their destinations may not exist.
            """
        case .imagesHTML:
            return """
            ![Kit app icon](kit-icon.png)

            ## Fallback content

            A Markdown image is represented by its alt text: ![A diagram of the delivery path](https://example.com/diagram.png).
            Inline HTML stays visible as text: <span>release candidate</span>.

            <div class="notice">
              Raw HTML is shown as code rather than rendered.
            </div>
            """
        case .nestedFormatting:
            return """
            ## Review notes

            **The *first sentence* is important**, and *this has `inline code` inside emphasis*.
            A [**bold link** with *emphasis*](https://example.com/review) keeps its destination.

            > **Decision:** keep the *existing behavior*.
            >
            > - Check `render()` in the **narrow view**.
            > - Read the [*review notes*](https://example.com/notes).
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
        case .tableAlignment:
            return """
            ## Alignment and wrapping

            | Left | Center | Right |
            | :--- | :---: | ---: |
            | A short label | Ready | 12 |
            | This deliberately long description wraps across multiple lines when the transcript is narrow, while the other columns remain readable. | In review | 1,240 |
            | **Emphasized** text and `inline code` | [Details](https://example.com/details) | 98 |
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
        case .codeWrapping:
            return """
            ## Long lines and box drawing

            ```text
            A deliberately long log line: the renderer should preserve indentation and make the entire message readable when this line extends beyond the available transcript width.
            ┌──────────────┬──────────────┐
            │ Input        │ Output       │
            ├──────────────┼──────────────┤
            │ draft delta  │ visible text │
            └──────────────┴──────────────┘
                Indentation stays aligned with the surrounding code.
            ```
            """
        case .unfinished:
            return """
            ## Still arriving

            A partially written [link](https://example.com/review and **unfinished emphasis

            ```swift
            let message = "Still arriving"
            if message.isEmpty {
                print(message)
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
        case .modelDiagrams:
            return """
            ## Data model

            ```mermaid
            classDiagram
              class Order {
                -number: String
                +total() Money
              }
              Order "1" *-- "0..*" Line: contains
              Line ..> Money: uses
            ```

            ```mermaid
            erDiagram
              CUSTOMER {
                int id PK
                string name
              }
              CUSTOMER ||--o{ ORDER : places
            ```
            """
        case .planningDiagrams:
            return """
            ## Planning

            ```mermaid
            mindmap
              release((Release))
                build[Build]
                  Package
                  Sign
                verify(Verify)
                Publish
            ```

            ```mermaid
            pie showData
              title Time allocation
              "Build" : 5.5
              "Review" : 3
              "Support" : 1.5
            ```
            """
        case .scheduleDiagrams:
            return """
            ## Release schedule

            ```mermaid
            gantt
              title Release plan
              dateFormat YYYY-MM-DD
              section Build
                Sketch : sketch, 2028-02-24, 3d
                Implement : impl, after sketch, 1w
              section Ship
                Review : review, after impl, 2028-03-07
                Release : milestone, after review, 0d
            ```

            ```mermaid
            timeline
              title Product rollout
              section Preview
                Monday : Publish preview : Invite testers
                Wednesday : Open public beta
              section Launch
                Friday : Ship to everyone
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
#endif
