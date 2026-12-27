#if DEBUG
import Foundation
import KitClient

/// One self-contained UI test environment: saved servers plus the stub
/// network answering for them.
struct UITestScenario {
    let servers: [SavedServer]
    let network: StubNetwork
}

/// Named scenarios selected by `KIT_UITEST_SCENARIO` in `XCUIApplication.launchEnvironment`.
enum UITestScenarios {
    private static let defaultServer = SavedServer(name: "studio", kind: .url, address: "http://127.0.0.1:1")

    static func make(_ name: String) -> UITestScenario? {
        switch name {
        case "sessions": sessionsScenario()
        case "dock": dockScenario()
        case "dock-detail": dockDetailScenario()
        case "dock-overflow": dockOverflowScenario()
        case "figures": figuresScenario()
        case "long-reply": longReplyScenario()
        case "session-links": sessionLinksScenario()
        case "shell": shellScenario()
        case "composer": composerScenario()
        case "commands": commandsScenario()
        case "new-session": newSessionScenario()
        case "session-menu": sessionMenuScenario()
        case "session-deleted": sessionDeletedScenario()
        default: nil
        }
    }

    // MARK: Sessions

    /// Two sessions with readable prose transcripts for list navigation and
    /// Select Text testing.
    private static func sessionsScenario() -> UITestScenario {
        let now = Date()
        let first = SessionExcerpt(
            id: "sess_sse",
            title: "Fix SSE reconnect",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-3600)),
            lastActivity: timestamp(now.addingTimeInterval(-60)),
            messages: [
                TranscriptMessage(id: "m1", role: "user", text: "Why does the stream drop after backgrounding?", tools: []),
                TranscriptMessage(
                    id: "m2",
                    role: "assistant",
                    text: "The watcher cancels cleanly when the scene leaves the foreground and reconnects from a fresh snapshot when the app becomes active again.",
                    tools: []
                ),
            ]
        )
        let second = SessionExcerpt(
            id: "sess_notes",
            title: "Release notes",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-7200)),
            lastActivity: timestamp(now.addingTimeInterval(-300)),
            messages: [
                TranscriptMessage(id: "m3", role: "user", text: "Summarize what changed in this build.", tools: []),
                TranscriptMessage(
                    id: "m4",
                    role: "assistant",
                    text: "iOS UI tests can now run directly against an in-memory stub service without pairing or a live server.",
                    tools: []
                ),
            ]
        )
        let server = StubServer(sessions: [first, second])
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Dock

    /// One session whose scripted turn walks through all three interaction dock
    /// kinds in sequence: select -> confirm -> guided questions -> done.
    private static func dockScenario() -> UITestScenario {
        let now = Date()
        let session = SessionExcerpt(
            id: "sess_dock",
            title: "Dock flow",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "d1", role: "assistant", text: "Ready whenever you are.", tools: []),
            ]
        )

        let selectRequest = WireInteractionRequest(
            id: "interaction_select",
            sessionId: session.id,
            kind: .value2,
            title: "Pick a color",
            options: [
                WireInteractionOption(id: "red", label: "Red", detail: nil),
                WireInteractionOption(id: "green", label: "Green", detail: nil),
            ],
            createdAt: "2026-01-01T00:00:01Z"
        )
        let confirmRequest = WireInteractionRequest(
            id: "interaction_confirm",
            sessionId: session.id,
            kind: .value0,
            title: "Ship it?",
            createdAt: "2026-01-01T00:00:02Z"
        )
        let guidedRequest = WireInteractionRequest(
            id: "interaction_guided",
            sessionId: session.id,
            kind: .value3,
            title: "Plan",
            questions: [
                WireInteractionQuestion(
                    id: "size",
                    prompt: "Size",
                    detail: nil,
                    kind: .value1,
                    required: true,
                    options: [
                        WireInteractionOption(id: "small", label: "Small", detail: nil),
                        WireInteractionOption(id: "large", label: "Large", detail: nil),
                    ]
                ),
                WireInteractionQuestion(
                    id: "notes",
                    prompt: "Notes",
                    detail: nil,
                    kind: .value0,
                    required: false,
                    options: nil
                ),
            ],
            createdAt: "2026-01-01T00:00:03Z"
        )

        let server = StubServer(
            sessions: [session],
            onPrompt: { server, id, _ in
                await server.update(id) { session in
                    session.pendingInteractions = [selectRequest]
                }
            },
            onInteraction: { server, id, response in
                switch response.requestId {
                case selectRequest.id:
                    await server.update(id) { session in
                        session.pendingInteractions = [confirmRequest]
                    }
                case confirmRequest.id:
                    await server.update(id) { session in
                        session.pendingInteractions = [guidedRequest]
                    }
                case guidedRequest.id:
                    let replyID = await server.makeMessageID()
                    await server.update(id) { session in
                        session.pendingInteractions = nil
                        session.activeRunID = nil
                        session.activity = nil
                        session.messages.append(TranscriptMessage(id: replyID, role: "assistant", text: "done", tools: []))
                    }
                default:
                    break
                }
            }
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Dock detail

    /// Walks through all four question kinds with titles, details, and option
    /// details: confirmation -> typed input -> choice -> guided questions.
    private static func dockDetailScenario() -> UITestScenario {
        let now = Date()
        let confirm = WireInteractionRequest(
            id: "interaction_detail_confirm",
            sessionId: "sess_dock_detail",
            kind: .value0,
            title: "Push the branch?",
            detail: "It is 3 commits ahead of origin/main.",
            createdAt: "2026-01-01T00:00:01Z"
        )
        let input = WireInteractionRequest(
            id: "interaction_detail_input",
            sessionId: "sess_dock_detail",
            kind: .value1,
            title: "Name the release",
            detail: "Use the version, like v0.67.0.",
            createdAt: "2026-01-01T00:00:02Z"
        )
        let choice = WireInteractionRequest(
            id: "interaction_detail_choice",
            sessionId: "sess_dock_detail",
            kind: .value2,
            title: "Which build?",
            detail: "Pick where the build goes.",
            options: [
                WireInteractionOption(id: "beta", label: "TestFlight", detail: "Internal testers get it."),
                WireInteractionOption(id: "prod", label: "App Store", detail: "Submitted for public release."),
            ],
            createdAt: "2026-01-01T00:00:03Z"
        )
        let guided = WireInteractionRequest(
            id: "interaction_detail_guided",
            sessionId: "sess_dock_detail",
            kind: .value3,
            title: "Release setup",
            detail: "Two questions before the release.",
            questions: [
                WireInteractionQuestion(
                    id: "notes",
                    prompt: "Release notes?",
                    detail: "One line is enough.",
                    kind: .value0,
                    required: true,
                    options: nil
                ),
                WireInteractionQuestion(
                    id: "ship",
                    prompt: "Ship it?",
                    detail: nil,
                    kind: .value3,
                    required: false,
                    options: nil
                ),
            ],
            createdAt: "2026-01-01T00:00:04Z"
        )

        var session = SessionExcerpt(
            id: "sess_dock_detail",
            title: "Dock detail",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "dd1", role: "user", text: "Prepare the release.", tools: []),
            ],
            activeRunID: "stub_turn_detail"
        )
        session.pendingInteractions = [confirm]

        let server = StubServer(
            sessions: [session],
            onInteraction: { server, id, response in
                switch response.requestId {
                case confirm.id:
                    await server.update(id) { $0.pendingInteractions = [input] }
                case input.id:
                    await server.update(id) { $0.pendingInteractions = [choice] }
                case choice.id:
                    await server.update(id) { $0.pendingInteractions = [guided] }
                case guided.id:
                    await server.update(id) {
                        $0.pendingInteractions = nil
                        $0.activeRunID = nil
                        $0.activity = nil
                    }
                default:
                    break
                }
            }
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Dock overflow

    /// A long plugin confirmation with wide command, wide table, and long note.
    private static func dockOverflowScenario() -> UITestScenario {
        let now = Date()
        let title = "Deploy the release branch to production, run the database migrations, "
            + "and restart every worker in all three regions?"
        let detail = """
        This will run the following command on `deploy-01.us-east-1.internal.example.com`:

        ```sh
        kubectl --context production-us-east-1 --namespace payments rollout restart deployment/payments-api deployment/payments-worker deployment/payments-scheduler
        ```

        It touches `/srv/releases/2026-11-04/payments-api/config/production/feature-flags.override.yaml` and https://dashboard.example.com/clusters/production-us-east-1/namespaces/payments/deployments?view=rollout&since=2026-11-04T00:00:00Z

        | Region | Cluster | Workers | Expected downtime |
        | --- | --- | --- | --- |
        | us-east-1 | production-us-east-1-blue | 24 | none (rolling) |
        | eu-west-1 | production-eu-west-1-green | 16 | none (rolling) |
        | ap-southeast-2 | production-ap-southeast-2-blue | 8 | about 30 seconds |

        Migrations to apply:

        1. `20261104_add_settlement_batches_and_backfill_from_ledger_entries`
        2. `20261104_drop_legacy_payout_columns`

        > **Warning:** the second migration can't be rolled back.

        Line 1 of a long note.
        Line 2 of a long note.
        Line 3 of a long note.
        Line 4 of a long note.
        Line 5 of a long note.
        The last line of the message.
        """
        let request = WireInteractionRequest(
            plugin: WirePluginInteractionOwner(pluginId: "dock-overflow", instance: "default"),
            confirmLabel: "Deploy",
            cancelLabel: "Not now",
            id: "interaction_overflow_confirm",
            sessionId: "sess_overflow",
            kind: .value0,
            title: title,
            detail: detail,
            createdAt: "2026-01-01T00:00:01Z"
        )
        var session = SessionExcerpt(
            id: "sess_overflow",
            title: "Dock overflow",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "ov1", role: "assistant", text: "Waiting for deployment confirmation.", tools: []),
            ],
            activeRunID: "stub_turn_overflow"
        )
        session.pendingInteractions = [request]
        let server = StubServer(
            sessions: [session],
            onInteraction: { server, id, _ in
                await server.update(id) {
                    $0.pendingInteractions = nil
                    $0.activeRunID = nil
                    $0.activity = nil
                }
            }
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Figures

    /// A session containing a Mermaid diagram alongside structured figures.
    private static func figuresScenario() -> UITestScenario {
        let now = Date()
        let message = """
        Figures demo

        ```mermaid
        flowchart LR
          A[Client] --> B{Paired?}
          B -- yes --> C[Open the event stream]
          B -- no --> D[Show the pairing code]
          C --> E[Draw the transcript]
          D --> A
        ```

        ```compare title="Session store"
        | | **SQLite** | Postgres | DuckDB |
        | --- | --- | --- | --- |
        | Embedded | yes | no | yes |
        | Concurrent writes | no | yes | no |
        | SQL | yes | yes | yes |
        | Zero setup | yes | no | yes |
        ```

        ```steps title="Release"
        1. Freeze the tokens
        2. **Ship the registry JSON**

           Waiting on the CDN purge before the registry index can update.

        3. Write the postmortem
        ```

        ```checklist title="Web adoption"
        - [x] Port the figure renderer
        - [ ] Web adoption branch — two parts

          Lands once both are done.

          - [x] Rebase on main
          - [ ] **Second approval** — in review
        - [ ] Update docs/figures.md
        ```
        """
        let session = SessionExcerpt(
            id: "sess_figures",
            title: "Figures demo",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "fig1", role: "assistant", text: message, tools: []),
            ]
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: StubServer(sessions: [session])))
    }

    // MARK: Long reply

    /// Replies with a multi-screen markdown reply when the prompt contains
    /// "long", and a short one-line reply otherwise, echoing the prompt's #tag.
    private static func longReplyScenario() -> UITestScenario {
        let now = Date()
        let session = SessionExcerpt(
            id: "sess_long_reply",
            title: "Long reply demo",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "lr0", role: "assistant", text: "Ready to explain the reconnect fix.", tools: []),
            ]
        )
        let server = StubServer(
            sessions: [session],
            onPrompt: { server, id, input in
                try? await Task.sleep(for: .milliseconds(250))
                let tag = Self.hashTag(in: input.text)
                let body: String
                if input.text.lowercased().contains("long") {
                    let steps = (1...30).map { n in
                        "\(n). Step \(n) of the fix: keep the cursor from the last event the client applied, and resume the stream from it so nothing between the drop and the reconnect is lost or applied twice."
                    }.joined(separator: "\n\n")
                    body = """
                    LONG-REPLY-TOP \(tag) The reconnect drops events because the cursor is read before the stream is open.

                    - **What changed:**
                      - NESTED-ITEM \(tag) If a run is still going, or the last message isn't a reply, the session opens at the end as before.
                      - Coming back from another screen, like Changes, returns to the reply instead of the end.
                    - **Tests:** they pass.

                    \(steps)

                    LONG-REPLY-END That covers it.
                    """
                } else {
                    body = "SHORT-REPLY \(tag) Done."
                }
                let replyID = await server.makeMessageID()
                await server.update(id) { session in
                    session.activeRunID = nil
                    session.activity = nil
                    session.messages.append(TranscriptMessage(id: replyID, role: "assistant", text: body, tools: []))
                }
            }
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Session links

    /// Two sessions so a mention `#[session:sess_target]` in the first opens
    /// the second session over it.
    private static func sessionLinksScenario() -> UITestScenario {
        let now = Date()
        let source = SessionExcerpt(
            id: "sess_source",
            title: "Link source",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "sl1", role: "assistant", text: "Ready to cross-reference another session.", tools: []),
            ]
        )
        let target = SessionExcerpt(
            id: "sess_target",
            title: "Cursor notes",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-1200)),
            lastActivity: timestamp(now.addingTimeInterval(-120)),
            messages: [
                TranscriptMessage(id: "sl2", role: "assistant", text: "The cursor advances after each event is applied.", tools: []),
            ]
        )
        let server = StubServer(
            sessions: [source, target],
            onPrompt: { server, id, _ in
                let replyID = await server.makeMessageID()
                await server.update(id) { session in
                    session.activeRunID = nil
                    session.activity = nil
                    session.messages.append(TranscriptMessage(id: replyID, role: "assistant", text: "Noted.", tools: []))
                }
            }
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Shell

    /// One idle session for running, hiding, aborting, and failing shell commands.
    private static func shellScenario() -> UITestScenario {
        let now = Date()
        let session = SessionExcerpt(
            id: "sess_shell",
            title: "Shell flow",
            sourceTitle: "Kit server",
            model: "stub/model",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "sh1", role: "assistant", text: "Ready for shell commands.", tools: []),
            ]
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: StubServer(sessions: [session])))
    }

    // MARK: Composer

    /// Supports send/queue/abort, scrolling up while sending, and holding scroll
    /// position while a delayed reply completes.
    private static func composerScenario() -> UITestScenario {
        let now = Date()
        let seedMessages = (1...6).flatMap { index in
            [
                TranscriptMessage(id: "cm_u\(index)", role: "user", text: "Earlier question \(index)", tools: []),
                TranscriptMessage(id: "cm_a\(index)", role: "assistant",
                                  text: "Earlier answer \(index) with enough prose to give the transcript scrollable height before new turns begin.",
                                  tools: []),
            ]
        }
        let session = SessionExcerpt(
            id: "sess_composer",
            title: "Composer flow",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: seedMessages,
            configurationRevision: 1
        )

        let server = StubServer(
            sessions: [session],
            onPrompt: { server, id, input in
                let text = input.text
                if text.contains("sleep 45") {
                    // Stay running until the test aborts it.
                    return
                }
                if text.contains("sleep 15") {
                    // Stay running long enough for the test to scroll up and read the anchor.
                    try? await Task.sleep(for: .seconds(4))
                    guard (try? await server.snapshot(id).activeRunID) != nil else { return }
                    let list = (1...40).map { "- \($0)" }.joined(separator: "\n")
                    let replyID = await server.makeMessageID()
                    await server.update(id) { session in
                        session.activeRunID = nil
                        session.activity = nil
                        session.messages.append(TranscriptMessage(id: replyID, role: "assistant", text: list, tools: []))
                    }
                    return
                }
                if text.contains("numbers 1 to 30") {
                    // Pause long enough for Stop to be observed before the reply finishes.
                    try? await Task.sleep(for: .milliseconds(2500))
                    guard (try? await server.snapshot(id).activeRunID) != nil else { return }
                    let list = (1...30).map { "- \($0)" }.joined(separator: "\n")
                    let replyID = await server.makeMessageID()
                    await server.update(id) { session in
                        session.activeRunID = nil
                        session.activity = nil
                        session.messages.append(TranscriptMessage(id: replyID, role: "assistant", text: list, tools: []))
                    }
                    return
                }
                if let range = text.range(of: #"anchor\d+"#, options: .regularExpression) {
                    let word = String(text[range])
                    try? await Task.sleep(for: .milliseconds(250))
                    guard (try? await server.snapshot(id).activeRunID) != nil else { return }
                    let replyID = await server.makeMessageID()
                    await server.update(id) { session in
                        session.activeRunID = nil
                        session.activity = nil
                        session.messages.append(TranscriptMessage(id: replyID, role: "assistant", text: word, tools: []))
                    }
                    return
                }
                if let range = text.range(of: #"end\d+"#, options: .regularExpression) {
                    let word = String(text[range])
                    try? await Task.sleep(for: .milliseconds(300))
                    guard (try? await server.snapshot(id).activeRunID) != nil else { return }
                    let body = "- 1\n- 2\n- 3\n- 4\n- 5\n\n\(word)"
                    let replyID = await server.makeMessageID()
                    await server.update(id) { session in
                        session.activeRunID = nil
                        session.activity = nil
                        session.messages.append(TranscriptMessage(id: replyID, role: "assistant", text: body, tools: []))
                    }
                    return
                }
                let replyID = await server.makeMessageID()
                await server.update(id) { session in
                    session.activeRunID = nil
                    session.activity = nil
                    session.messages.append(TranscriptMessage(id: replyID, role: "assistant", text: "Done.", tools: []))
                }
            }
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Commands

    /// A session in `/Users/demo/project` with a `review` prompt command so
    /// command search, chip editing, model picker, reload, and cd all run.
    private static func commandsScenario() -> UITestScenario {
        let now = Date()
        let session = SessionExcerpt(
            id: "sess_commands",
            title: "Commands flow",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "project",
            cwd: "/Users/demo/project",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "cmd1", role: "assistant", text: "Ready for commands.", tools: []),
            ],
            promptCommands: [
                PromptCommand(
                    name: "review",
                    description: "Review the working tree",
                    source: "project",
                    location: "/Users/demo/project/.kit/commands/review.md"
                ),
            ],
            configurationRevision: 1
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: StubServer(sessions: [session])))
    }

    // MARK: New session

    /// Existing sessions seed recent folder suggestions while `/Users/demo/kit-ios-no-such-folder`
    /// is rejected with HTTP 400.
    private static func newSessionScenario() -> UITestScenario {
        let now = Date()
        let existing = SessionExcerpt(
            id: "sess_seed",
            title: "Seed session",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "project",
            cwd: "/Users/demo/project",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "ns1", role: "assistant", text: "Existing workspace.", tools: []),
            ],
            configurationRevision: 1
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: StubServer(sessions: [existing])))
    }

    // MARK: Session menu

    /// A session with two configurable models and thinking levels for Details,
    /// rename, model/thinking changes, fork, and delete.
    private static func sessionMenuScenario() -> UITestScenario {
        let now = Date()
        let session = SessionExcerpt(
            id: "sess_menu",
            title: "Menu flow",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            contextTokens: 12_400,
            contextWindow: 128_000,
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "sm1", role: "user", text: "Check the session details.", tools: []),
                TranscriptMessage(id: "sm2", role: "assistant", text: "Everything is ready.", tools: []),
            ],
            configurationRevision: 1
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: StubServer(sessions: [session])))
    }

    // MARK: Session deleted

    /// Deletes the session shortly after its stream is opened so the app's
    /// deletion watch closes the open screen and removes its row (ADR 0089).
    private static func sessionDeletedScenario() -> UITestScenario {
        let now = Date()
        let session = SessionExcerpt(
            id: "sess_deleted",
            title: "Deleted elsewhere",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "sd1", role: "assistant", text: "Open this session to observe deletion.", tools: []),
            ],
            configurationRevision: 1
        )
        let server = StubServer(
            sessions: [session],
            onWatch: { server, id in
                guard id == session.id else { return }
                try? await Task.sleep(for: .seconds(2))
                try? await server.delete(id)
            }
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    private static func hashTag(in text: String) -> String {
        guard let range = text.range(of: #"#(\w+)"#, options: .regularExpression) else { return "" }
        return String(text[range].dropFirst())
    }

    private static func timestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
#endif
