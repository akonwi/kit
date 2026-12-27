#if DEBUG
import Foundation
import KitClient
import UIKit

/// One self-contained UI test environment: saved servers plus the stub
/// network answering for them.
struct UITestScenario {
    let name: String
    let servers: [SavedServer]
    let network: StubNetwork

    init(name: String = "default", servers: [SavedServer], network: StubNetwork) {
        self.name = name
        self.servers = servers
        self.network = network
    }
}

/// Named scenarios selected by `KIT_UITEST_SCENARIO` in `XCUIApplication.launchEnvironment`.
enum UITestScenarios {
    private static let defaultServer = SavedServer(name: "studio", kind: .url, address: "http://127.0.0.1:1")

    static func make(_ name: String) -> UITestScenario? {
        let scenario: UITestScenario? = switch name {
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
        case "gallery": galleryScenario()
        case "tables": tablesScenario()
        case "files": filesScenario()
        case "subagents": subagentsScenario()
        case "changes": changesScenario(staleComment: false)
        case "changed-comment": changesScenario(staleComment: true)
        case "scratchpad": scratchpadScenario()
        default: nil
        }
        return scenario.map { UITestScenario(name: name, servers: $0.servers, network: $0.network) }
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

    // MARK: Gallery

    /// A session with a 4-image filmstrip (`photo-1.png`, `photo-2.png`,
    /// `screenshot.png`, `photo-3.png`) backed by generated distinct PNGs.
    private static func galleryScenario() -> UITestScenario {
        let now = Date()
        let sessionID = "sess_gallery"
        let specs: [(id: String, name: String, palette: [UIColor])] = [
            ("att_photo_1", "photo-1.png", [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemBlue, .systemPurple]),
            ("att_photo_2", "photo-2.png", [.systemTeal, .systemIndigo, .systemCyan, .systemMint]),
            ("att_screenshot", "screenshot.png", [.systemPink, .systemBrown, .systemGray, .systemOrange]),
            ("att_photo_3", "photo-3.png", [.systemGreen, .systemBlue, .systemRed, .systemYellow]),
        ]
        var stubAttachments: [StubServer.StubAttachment] = []
        var transcriptAttachments: [TranscriptAttachment] = []
        for (index, spec) in specs.enumerated() {
            let png = makePatternPNG(width: 600, height: 400, colors: spec.palette)
            let info = WireAttachmentInfo(
                id: spec.id,
                sessionId: sessionID,
                filename: spec.name,
                mediaType: "image/png",
                size: Int64(png.count),
                sha256: String(repeating: "\(index + 1)", count: 64),
                createdAt: "2026-01-01T00:00:00Z",
                width: 600,
                height: 400
            )
            stubAttachments.append(.init(info: info, data: png))
            transcriptAttachments.append(TranscriptAttachment(id: spec.id, filename: spec.name, mediaType: "image/png", isImage: true))
        }
        let session = SessionExcerpt(
            id: sessionID,
            title: "Gallery demo",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "gal1", role: "user", text: "Four screenshots from the run.", tools: [],
                                  attachments: transcriptAttachments),
                TranscriptMessage(id: "gal2", role: "assistant", text: "All four images are attached.", tools: []),
            ],
            configurationRevision: 1
        )
        let server = StubServer(attachments: stubAttachments, sessions: [session])
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Tables

    /// Workspace with `orders.csv`, 300-row `wide.tsv`, and malformed `broken.csv`.
    private static func tablesScenario() -> UITestScenario {
        let now = Date()
        let orders = """
        Order,Units,Notes
        A-105,2,"Deliver after 4,
        use west door"
        A-104,10,Backorder
        A-106,24,Ready
        """
        let weekHeaders = (1...24).map { "Week \($0)" }
        let columns = ["Order", "Customer", "Region", "Units", "Price", "Status"] + weekHeaders
        let regions = ["NE", "SW", "EU", "APAC"]
        let statuses = ["Ready", "Backorder", "Hold for QA", ""]
        var wideLines = [columns.joined(separator: "\t")]
        wideLines.reserveCapacity(301)
        for row in 1...300 {
            let orderID = String(format: "B-%05d", row)
            var values = [
                orderID,
                "Customer \(100 + (row * 17) % 3900)",
                regions[row % regions.count],
                "\(1 + (row * 13) % 500)",
                String(format: "%.2f", Double(5 + (row * 29) % 990) + 0.5),
                statuses[row % statuses.count],
            ]
            values += (1...24).map { "\((row + $0) % 90)" }
            wideLines.append(values.joined(separator: "\t"))
        }
        let broken = "Order,Units,Notes\nA-104,10,Backorder\nA-105,2,\"Deliver after 4,\nuse west door\nA-106,24,Ready\n"

        let files: [(String, StubServer.StubFile)] = [
            ("orders.csv", .init(text: orders + "\n", revision: StubServer.fileRevision(1))),
            ("wide.tsv", .init(text: wideLines.joined(separator: "\n") + "\n", revision: StubServer.fileRevision(2))),
            ("broken.csv", .init(text: broken, revision: StubServer.fileRevision(3))),
        ]
        let session = SessionExcerpt(
            id: "sess_tables",
            title: "Tables demo",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "tables",
            cwd: "/Users/demo/tables",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "tb1", role: "assistant", text: "Open orders.csv, wide.tsv, or broken.csv.", tools: []),
            ],
            configurationRevision: 1
        )
        let server = StubServer(files: files, sessions: [session])
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Files

    /// Workspace with `Sources/Client/HTTPClient.swift`, `docs/pairing.md`,
    /// `sample.zip`, and `logo.png`, plus a reply with a `[workspace logo](./logo.png)` link.
    private static func filesScenario() -> UITestScenario {
        let now = Date()
        var swiftLines = ["import Foundation", "", "/// A client for the Kit session API."]
        for i in 1...60 {
            if i % 20 == 1 {
                swiftLines.append("// MARK: Section \(i / 20 + 1)")
            } else if i % 7 == 0 {
                swiftLines.append("    let value\(i) = \"string \(i)\" // note \(i)")
            } else if i % 5 == 0 {
                swiftLines.append("    func step\(i)(_ input: Int) -> Int { input * \(i) }")
            } else {
                swiftLines.append("    var field\(i): Int = \(i)")
            }
        }
        let pairingMD = """
        # Pairing a device

        A paired device holds its own credential for one server. Pair from the machine that runs the server, then enter the code on the device.

        ```sh
        kit server pair
        ```

        ## Codes

        - A code works once and expires after five minutes.
        - Remove a device with `kit server devices`.
        """
        let logoPNG = makePatternPNG(width: 120, height: 120, colors: [.systemBlue, .systemTeal, .systemIndigo])
        // Valid ZIP header with binary bytes so FileReader classifies it as binary.
        let binaryZip = Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0xFF, 0xFE, 0x00, 0x01])

        let files: [(String, StubServer.StubFile)] = [
            ("Sources/Client/HTTPClient.swift", .init(text: swiftLines.joined(separator: "\n") + "\n", revision: StubServer.fileRevision(10))),
            ("docs/pairing.md", .init(text: pairingMD + "\n", revision: StubServer.fileRevision(11))),
            ("sample.zip", .init(data: binaryZip, revision: StubServer.fileRevision(12))),
            ("logo.png", .init(data: logoPNG, revision: StubServer.fileRevision(13))),
            ("README.md", .init(text: "# Demo\n\nA project for the iOS Files test.\n", revision: StubServer.fileRevision(14))),
        ]
        let session = SessionExcerpt(
            id: "sess_files",
            title: "Files demo",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "files",
            cwd: "/Users/demo/files",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "fl1", role: "assistant", text: "Browse the workspace files from the menu.", tools: []),
            ],
            configurationRevision: 1
        )
        let server = StubServer(
            files: files,
            sessions: [session],
            onPrompt: { server, id, input in
                let replyText = input.text == "Show the workspace logo"
                    ? "Open the [workspace logo](./logo.png)."
                    : "Got your comment."
                let replyID = await server.makeMessageID()
                await server.update(id) { session in
                    session.activeRunID = nil
                    session.activity = nil
                    session.messages.append(TranscriptMessage(id: replyID, role: "assistant", text: replyText, tools: []))
                }
            }
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Subagents

    /// Five subagents (`tester` failed, `reviewer` working, `scout`/`librarian`/`designer` done)
    /// with transcripts and Main-transcript start links.
    private static func subagentsScenario() -> UITestScenario {
        let now = Date()
        let items: [SubagentRoster.Item] = [
            .init(name: "tester", description: "Runs tests", model: "openai/gpt-5.5", status: "failed",
                  conversationID: "conv_tester", updatedAt: timestamp(now.addingTimeInterval(-20)),
                  thinkingLevel: "high", generation: 1),
            .init(name: "reviewer", description: "Reviews diffs", model: "openai/gpt-5.5", status: "running",
                  conversationID: "conv_reviewer", updatedAt: timestamp(now.addingTimeInterval(-10)),
                  thinkingLevel: "high", generation: 1, activeTaskID: "task_rev"),
            .init(name: "scout", description: "Searches code", model: "openai/gpt-5.5", status: "idle",
                  conversationID: "conv_scout", updatedAt: timestamp(now.addingTimeInterval(-40)),
                  thinkingLevel: "medium", generation: 1),
            .init(name: "librarian", description: "Reads docs", model: "openai/gpt-5.5", status: "idle",
                  conversationID: "conv_librarian", updatedAt: timestamp(now.addingTimeInterval(-50)),
                  thinkingLevel: "medium", generation: 1),
            .init(name: "designer", description: "Checks UI", model: "openai/gpt-5.5", status: "idle",
                  conversationID: "conv_designer", updatedAt: timestamp(now.addingTimeInterval(-60)),
                  thinkingLevel: "medium", generation: 1),
        ]
        let transcripts: [String: [TranscriptMessage]] = [
            "conv_reviewer": [
                TranscriptMessage(id: "rev_1", role: "user", text: "Review the SSE resume change and flag any ordering bugs.", tools: []),
                TranscriptMessage(id: "rev_2", role: "assistant", text: "Checking cursor handling on reconnect.", tools: []),
            ],
            "conv_tester": [
                TranscriptMessage(id: "tst_1", role: "user", text: "Run the reconnect stress test.", tools: []),
                TranscriptMessage(id: "tst_2", role: "assistant", text: "Encountered a timeout on iteration 4.", tools: []),
            ],
            "conv_scout": [
                TranscriptMessage(id: "sct_1", role: "user", text: "Locate all callers of resume.", tools: []),
                TranscriptMessage(id: "sct_2", role: "assistant", text: "Found 3 callers.", tools: []),
            ],
            "conv_librarian": [
                TranscriptMessage(id: "lib_1", role: "user", text: "Find the cursor protocol ADR.", tools: []),
                TranscriptMessage(id: "lib_2", role: "assistant", text: "ADR 0089 covers deletion and stream resumption.", tools: []),
            ],
            "conv_designer": [
                TranscriptMessage(id: "des_1", role: "user", text: "Audit the strip spacing.", tools: []),
                TranscriptMessage(id: "des_2", role: "assistant", text: "Spacing matches the design spec.", tools: []),
            ],
        ]
        let startTools = ["scout", "librarian", "designer", "tester", "reviewer"].enumerated().map { idx, name in
            ToolActivity(
                id: "tool_sub_\(idx)",
                name: "subagent",
                summary: "",
                output: "Started \(name)",
                arguments: #"{"action":"start","agent":"\#(name)","message":"Help with \#(name)"}"#,
                failed: false,
                status: "Done"
            )
        }
        let session = SessionExcerpt(
            id: "sess_subagents",
            title: "Subagents demo",
            sourceTitle: "Kit server",
            model: "openai/gpt-5.5",
            thinking: "high",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-10)),
            messages: [
                TranscriptMessage(id: "sa_u1", role: "user", text: "Coordinate the five agents.", tools: []),
                TranscriptMessage(id: "sa_t1", role: "tools", text: "", tools: startTools),
                TranscriptMessage(id: "sa_a1", role: "assistant", text: "All five subagents have been started.", tools: []),
            ],
            subagents: SubagentRoster(items: items),
            configurationRevision: 1
        )
        let server = StubServer(subagentTranscripts: transcripts, sessions: [session])
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    // MARK: Changes, comments & dictation

    /// A session with both Uncommitted (2 files: `README.md`, `Sources/App.swift`)
    /// and Branch (`Sources/BranchFile.swift`) diff targets, plus optional
    /// pre-seeded stale diff comment for `CommentsUITests.testChangedComment`.
    private static func changesScenario(staleComment: Bool) -> UITestScenario {
        let now = Date()
        let sessionID = "sess_changes"
        let wsID = StubServer.defaultWorkspaceID
        let baseOID = String(repeating: "a", count: 40)
        let headOID = String(repeating: "b", count: 40)
        let workingTargetID = "difftarget_working"
        let workingRev = "diffrev_working"
        let branchTargetID = "difftarget_branch"
        let branchRev = "diffrev_branch"

        let regular = WireDiffSide(kind: "regular", mode: 33188)
        let readmeSummary = WireDiffFileSummary(
            path: "README.md",
            fileRevision: "diff_file_readme",
            change: "modified",
            old: regular,
            new: regular,
            contentState: "text",
            reason: nil,
            additions: 4,
            deletions: 1
        )
        let appSummary = WireDiffFileSummary(
            path: "Sources/App.swift",
            fileRevision: "diff_file_app",
            change: "modified",
            old: regular,
            new: regular,
            contentState: "text",
            reason: nil,
            additions: 2,
            deletions: 0
        )
        let branchSummary = WireDiffFileSummary(
            path: "Sources/BranchFile.swift",
            fileRevision: "diff_file_branch",
            change: "added",
            old: WireDiffSide(kind: "missing", mode: 0),
            new: regular,
            contentState: "text",
            reason: nil,
            additions: 4,
            deletions: 0
        )

        let readmeHunks = [
            WireDiffHunk(
                oldStart: 1, oldCount: 5, newStart: 1, newCount: 8,
                continuedBefore: false, continuedAfter: false,
                lines: [
                    WireDiffLine(kind: "context", oldLine: 1, newLine: 1, content: "# Demo Project", hasTerminatingLF: true),
                    WireDiffLine(kind: "context", oldLine: 2, newLine: 2, content: "", hasTerminatingLF: true),
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 3, content: "Updated installation instructions.", hasTerminatingLF: true),
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 4, content: "Run tests with xcodebuild.", hasTerminatingLF: true),
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 5, content: "No live server is required for stubbed flows.", hasTerminatingLF: true),
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 6, content: "Keep pairing coverage in its own test.", hasTerminatingLF: true),
                    WireDiffLine(kind: "deletion", oldLine: 3, newLine: nil, content: "Old installation instructions.", hasTerminatingLF: true),
                    WireDiffLine(kind: "context", oldLine: 4, newLine: 7, content: "", hasTerminatingLF: true),
                    WireDiffLine(kind: "context", oldLine: 5, newLine: 8, content: "See docs for details.", hasTerminatingLF: true),
                ]
            ),
        ]
        let appHunks = [
            WireDiffHunk(
                oldStart: 1, oldCount: 3, newStart: 1, newCount: 5,
                continuedBefore: false, continuedAfter: false,
                lines: [
                    WireDiffLine(kind: "context", oldLine: 1, newLine: 1, content: "struct App {", hasTerminatingLF: true),
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 2, content: "    let version = \"1.0\"", hasTerminatingLF: true),
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 3, content: "    let mode = \"stub\"", hasTerminatingLF: true),
                    WireDiffLine(kind: "context", oldLine: 2, newLine: 4, content: "    func run() {}", hasTerminatingLF: true),
                    WireDiffLine(kind: "context", oldLine: 3, newLine: 5, content: "}", hasTerminatingLF: true),
                ]
            ),
        ]
        let branchHunks = [
            WireDiffHunk(
                oldStart: 0, oldCount: 0, newStart: 1, newCount: 4,
                continuedBefore: false, continuedAfter: false,
                lines: [
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 1, content: "enum BranchFeature {", hasTerminatingLF: true),
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 2, content: "    static let enabled = true", hasTerminatingLF: true),
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 3, content: "    static let name = \"demo\"", hasTerminatingLF: true),
                    WireDiffLine(kind: "addition", oldLine: nil, newLine: 4, content: "}", hasTerminatingLF: true),
                ]
            ),
        ]

        let workingBase = WireDiffEndpoint(kind: "commit", oid: baseOID)
        let workingHead = WireDiffEndpoint(kind: "working_tree", oid: nil)
        let workingEntry = WireDiffTargetEntry(
            reference: "working_tree",
            targetId: workingTargetID,
            kind: "working_tree",
            base: workingBase,
            head: workingHead,
            metadata: WireDiffTargetMetadata(label: "Uncommitted", refName: nil, baseRefName: nil,
                                             subject: nil, abbreviatedOid: nil, committedAt: nil),
            annotationCount: staleComment ? 1 : 0
        )
        let workingObs = WireDiffObservation(
            sessionId: sessionID,
            target: WireDiffTarget(id: workingTargetID, workspaceId: wsID, kind: "working_tree",
                                   repositoryPath: "/Users/demo/kit", base: workingBase, head: workingHead),
            revision: workingRev,
            head: WireDiffHead(state: "commit", oid: baseOID),
            indexSummary: "index_stub",
            complete: true,
            truncation: nil,
            omissions: []
        )

        let branchBase = WireDiffEndpoint(kind: "commit", oid: baseOID)
        let branchHead = WireDiffEndpoint(kind: "commit", oid: headOID)
        let branchEntry = WireDiffTargetEntry(
            reference: "branch:main",
            targetId: branchTargetID,
            kind: "branch",
            base: branchBase,
            head: branchHead,
            metadata: WireDiffTargetMetadata(label: "Branch", refName: "feat/demo", baseRefName: "main",
                                             subject: "Add branch feature", abbreviatedOid: "bbbbbbb", committedAt: nil),
            annotationCount: 0
        )
        let branchObs = WireDiffObservation(
            sessionId: sessionID,
            target: WireDiffTarget(id: branchTargetID, workspaceId: wsID, kind: "branch",
                                   repositoryPath: "/Users/demo/kit", base: branchBase, head: branchHead),
            revision: branchRev,
            head: WireDiffHead(state: "commit", oid: headOID),
            indexSummary: "index_branch",
            complete: true,
            truncation: nil,
            omissions: []
        )

        var initialAnnotations: [FileAnnotation] = []
        if staleComment {
            let staleAnchor = WireAnnotationAnchor(
                kind: .value1,
                workspaceFile: nil,
                workingTreeDiff: WireWorkingTreeDiffAnnotationAnchor(
                    targetId: workingTargetID,
                    targetRevision: "diffrev_previous",
                    path: "README.md",
                    fileRevision: "diff_file_previous",
                    side: "new",
                    startLine: 5,
                    endLine: 5
                )
            )
            if let note = try? FileAnnotation(
                id: 1,
                anchor: staleAnchor,
                body: "Is this line still right?",
                source: "client",
                stale: true,
                complete: true
            ) {
                initialAnnotations = [note]
            }
        }

        let session = SessionExcerpt(
            id: sessionID,
            title: "Changes flow",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "chg1", role: "assistant", text: "Ready to review the working tree changes.", tools: []),
            ],
            configurationRevision: 1,
            annotations: initialAnnotations.isEmpty ? nil : initialAnnotations,
            scratchpad: ScratchpadRecord(owner: sessionID, content: "# Notes\n", revision: 1, updatedAt: "2026-01-01T00:00:00Z")
        )

        let targets = [
            StubServer.StubDiffTarget(
                entry: workingEntry,
                observation: workingObs,
                files: [readmeSummary, appSummary],
                hunksByPath: ["README.md": readmeHunks, "Sources/App.swift": appHunks]
            ),
            StubServer.StubDiffTarget(
                entry: branchEntry,
                observation: branchObs,
                files: [branchSummary],
                hunksByPath: ["Sources/BranchFile.swift": branchHunks]
            ),
        ]

        let server = StubServer(
            diffTargets: targets,
            annotations: initialAnnotations.isEmpty ? [:] : [sessionID: initialAnnotations],
            scratchpads: [sessionID: ScratchpadRecord(owner: sessionID, content: "# Notes\n", revision: 1, updatedAt: "2026-01-01T00:00:00Z")],
            sessions: [session],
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

    // MARK: Scratchpad

    /// Seeds `# Plan` and injects the two concurrent-edit conflicts when the
    /// test writes `- [ ] Mine` and `- Push needs its own ADR.` at revisions 2 and 3.
    private static func scratchpadScenario() -> UITestScenario {
        let now = Date()
        let sessionID = "sess_scratchpad"
        let seed = "# Plan\n\n## Done\n- [x] Keep the cursor"
        let typed = seed + "\n- [ ] Try it on the phone"
        let shared = typed + "\n\n## Questions"
        let initialRecord = ScratchpadRecord(owner: sessionID, content: seed, revision: 1, updatedAt: "2026-01-01T00:00:00Z")

        let session = SessionExcerpt(
            id: sessionID,
            title: "Scratchpad flow",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "sp1", role: "assistant", text: "Open Scratchpad from the session menu.", tools: []),
            ],
            configurationRevision: 1,
            scratchpad: initialRecord
        )

        let server = StubServer(
            scratchpads: [sessionID: initialRecord],
            sessions: [session],
            onScratchpadConflict: { _, content, expectedRevision in
                if expectedRevision == 2 && content.contains("- [ ] Mine") {
                    return shared
                }
                if expectedRevision == 3 && content.contains("- Push needs its own ADR.") {
                    return seed
                }
                return nil
            }
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: server))
    }

    /// Generates a crisp PNG with distinct vertical color bands so zoom + pan
    /// visibly changes the center pixels.
    private static func makePatternPNG(width: Int, height: Int, colors: [UIColor]) -> Data {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.pngData { context in
            let bandWidth = size.width / CGFloat(max(colors.count, 1))
            for (index, color) in colors.enumerated() {
                color.setFill()
                context.fill(CGRect(x: CGFloat(index) * bandWidth, y: 0, width: bandWidth + 1, height: size.height))
            }
            // Add high-contrast horizontal stripe in the upper half for clear vertical landmarks too.
            UIColor.white.withAlphaComponent(0.35).setFill()
            context.fill(CGRect(x: 0, y: size.height * 0.2, width: size.width, height: size.height * 0.15))
        }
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
