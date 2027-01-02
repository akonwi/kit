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
        case "smoke": smokeScenario()
        case "session-list": sessionListScenario()
        case "session-offline": sessionListScenario(interrupted: true)
        case "gallery": galleryScenario()
        case "dock-overflow": dockOverflowScenario()
        case "long-reply": longReplyScenario()
        case "composer": composerScenario()
        case "changes": changesScenario()
        case "diagram": diagramScenario()
        default: nil
        }
        return scenario.map { UITestScenario(name: name, servers: $0.servers, network: $0.network) }
    }

    // MARK: Sessions

    /// Mixed activity, a fork, and a second server for checking the list
    /// before and after its selected server's last request is answered.
    private static func sessionListScenario(interrupted: Bool = false) -> UITestScenario {
        let now = Date()
        func session(_ id: String, _ title: String, minutes: Int, parent: String? = nil) -> SessionExcerpt {
            SessionExcerpt(id: id, title: title, parentSessionID: parent, sourceTitle: "Kit server",
                           model: "stub/fast", thinking: "off", workspace: "kit", cwd: "/Users/demo/kit",
                           date: timestamp(now.addingTimeInterval(Double(-60 * minutes))), messages: [])
        }
        var asking = session("focus", "Pick a refresh focus", minutes: 14)
        asking.pendingInteractions = [WireInteractionRequest(
            plugin: WirePluginInteractionOwner(pluginId: "preview", instance: "default"),
            confirmLabel: "Allow", cancelLabel: "Not now", id: "interaction_build", sessionId: asking.id,
            kind: .value0, title: "rm -rf .build && swift build", createdAt: asking.date)]
        var working = session("helper", "Document the OKLCH helper", minutes: 0)
        working.activeRunID = "stub_turn_helper"
        working.activity = "Running go test ./internal/session/..."
        let local = defaultServer
        let ranger = SavedServer(name: "ranger", kind: .url, address: "http://127.0.0.1:2")
        let mac = StubServer(serverID: local.name, sessions: [asking, working,
            session("lab", "Try OKLab before OKLCH", minutes: 1, parent: working.id),
            session("contrast", "Check the contrast", minutes: 6, parent: working.id),
            session("notes", "Release notes for 0.9", minutes: 23)])
        var overview = session("overview", "Ranger overview", minutes: 3)
        overview.cwd = "/Users/demo/src/ranger"
        // Let the list cache the request, miss one refresh, then recover
        // on Retry or the next poll without touching a real server.
        if interrupted {
            overview.pendingInteractions = [WireInteractionRequest(id: "interaction_theme", sessionId: overview.id,
                kind: .value2, title: "Which theme should ship first?", createdAt: overview.date)]
        }
        let remote = StubServer(serverID: ranger.name, sessions: [overview], failedListings: interrupted ? [2] : [])
        return UITestScenario(servers: [local, ranger], network: StubNetwork(server: mac, additionalServers: [ranger.name: remote]))
    }

    // MARK: Smoke

    /// Single-session scenario exercising Changes, Scratchpad, Open File, and
    /// subagent switching in one launch.
    private static func smokeScenario() -> UITestScenario {
        let now = Date()
        let sessionID = "sess_smoke"
        let pairingMD = """
        # Pairing a device

        A paired device holds its own credential for one server.
        """
        let reviewer = SubagentRoster.Item(
            name: "reviewer",
            description: "Reviews diffs",
            model: "openai/gpt-5.5",
            status: "idle",
            conversationID: "conv_reviewer",
            updatedAt: timestamp(now.addingTimeInterval(-10)),
            thinkingLevel: "high",
            generation: 1
        )
        let session = SessionExcerpt(
            id: sessionID,
            title: "Smoke session",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "sm1", role: "user", text: "Check the workspace.", tools: []),
                TranscriptMessage(id: "sm2", role: "assistant", text: "Everything is wired and ready.", tools: []),
            ],
            subagents: SubagentRoster(items: [reviewer]),
            configurationRevision: 1,
            scratchpad: ScratchpadRecord(owner: sessionID, content: "# Notes\n", revision: 1, updatedAt: "2026-01-01T00:00:00Z")
        )
        let server = StubServer(
            files: [("docs/pairing.md", .init(text: pairingMD + "\n", revision: StubServer.fileRevision(1)))],
            subagentTranscripts: [
                "conv_reviewer": [
                    TranscriptMessage(id: "rev_1", role: "user", text: "Review the change.", tools: []),
                    TranscriptMessage(id: "rev_2", role: "assistant", text: "Looks good.", tools: []),
                ],
            ],
            diffTargets: makeDiffTargets(sessionID: sessionID),
            scratchpads: [sessionID: ScratchpadRecord(owner: sessionID, content: "# Notes\n", revision: 1, updatedAt: "2026-01-01T00:00:00Z")],
            sessions: [session]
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
            model: "stub/fast",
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

    // MARK: Long reply

    /// Replies with a multi-screen markdown reply when the prompt contains
    /// "long", and a short one-line reply otherwise, echoing the prompt's #tag.
    private static func longReplyScenario() -> UITestScenario {
        let now = Date()
        let session = SessionExcerpt(
            id: "sess_long_reply",
            title: "Long reply demo",
            sourceTitle: "Kit server",
            model: "stub/fast",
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

    // MARK: Composer

    /// Holds scroll position while a delayed reply finishes.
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
                if text.contains("sleep 15") {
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

    // MARK: Diagram

    /// A reply with a one-node diagram, so the middle of it is a part.
    private static func diagramScenario() -> UITestScenario {
        let now = Date()
        let reply = """
        The send path:

        ```mermaid
        flowchart TD
          Send[Send the draft once]
        ```
        """
        let session = SessionExcerpt(
            id: "sess_diagram",
            title: "Diagram flow",
            sourceTitle: "Kit server",
            model: "stub/fast",
            thinking: "off",
            workspace: "kit",
            cwd: "/Users/demo/kit",
            date: timestamp(now.addingTimeInterval(-600)),
            lastActivity: timestamp(now.addingTimeInterval(-30)),
            messages: [
                TranscriptMessage(id: "dg1", role: "user", text: "Draw the send path.", tools: []),
                TranscriptMessage(id: "dg2", role: "assistant", text: reply, tools: []),
            ],
            configurationRevision: 1
        )
        return UITestScenario(servers: [defaultServer], network: StubNetwork(server: StubServer(sessions: [session])))
    }

    // MARK: Changes & dictation

    /// Session with uncommitted and branch diffs for drag-handle comments and
    /// dictation gestures.
    private static func changesScenario() -> UITestScenario {
        let now = Date()
        let sessionID = "sess_changes"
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
            configurationRevision: 1
        )
        let server = StubServer(
            // Longer than a screen, for commenting on lines the keyboard covers.
            files: [("Sources/Long.swift", .init(text: (1...80).map { "let value\($0) = \($0)\n" }.joined(),
                                                 revision: StubServer.fileRevision(1)))],
            diffTargets: makeDiffTargets(sessionID: sessionID),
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

    // MARK: Shared fixture builders

    private static func makeDiffTargets(sessionID: String) -> [StubServer.StubDiffTarget] {
        let wsID = StubServer.defaultWorkspaceID
        let baseOID = String(repeating: "a", count: 40)
        let headOID = String(repeating: "b", count: 40)
        let regular = WireDiffSide(kind: "regular", mode: 33188)

        let readmeSummary = WireDiffFileSummary(
            path: "README.md", fileRevision: "diff_file_readme", change: "modified",
            old: regular, new: regular, contentState: "text", reason: nil, additions: 4, deletions: 1
        )
        let appSummary = WireDiffFileSummary(
            path: "Sources/App.swift", fileRevision: "diff_file_app", change: "modified",
            old: regular, new: regular, contentState: "text", reason: nil, additions: 2, deletions: 0
        )
        let branchSummary = WireDiffFileSummary(
            path: "Sources/BranchFile.swift", fileRevision: "diff_file_branch", change: "added",
            old: WireDiffSide(kind: "missing", mode: 0), new: regular, contentState: "text", reason: nil, additions: 4, deletions: 0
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
            reference: "working_tree", targetId: "difftarget_working", kind: "working_tree",
            base: workingBase, head: workingHead,
            metadata: WireDiffTargetMetadata(label: "Uncommitted", refName: nil, baseRefName: nil,
                                             subject: nil, abbreviatedOid: nil, committedAt: nil),
            annotationCount: 0
        )
        let workingObs = WireDiffObservation(
            sessionId: sessionID,
            target: WireDiffTarget(id: "difftarget_working", workspaceId: wsID, kind: "working_tree",
                                   repositoryPath: "/Users/demo/kit", base: workingBase, head: workingHead),
            revision: "diffrev_working",
            head: WireDiffHead(state: "commit", oid: baseOID),
            indexSummary: "index_stub", complete: true, truncation: nil, omissions: []
        )

        let branchBase = WireDiffEndpoint(kind: "commit", oid: baseOID)
        let branchHead = WireDiffEndpoint(kind: "commit", oid: headOID)
        let branchEntry = WireDiffTargetEntry(
            reference: "branch:main", targetId: "difftarget_branch", kind: "branch",
            base: branchBase, head: branchHead,
            metadata: WireDiffTargetMetadata(label: "Branch", refName: "feat/demo", baseRefName: "main",
                                             subject: "Add branch feature", abbreviatedOid: "bbbbbbb", committedAt: nil),
            annotationCount: 0
        )
        let branchObs = WireDiffObservation(
            sessionId: sessionID,
            target: WireDiffTarget(id: "difftarget_branch", workspaceId: wsID, kind: "branch",
                                   repositoryPath: "/Users/demo/kit", base: branchBase, head: branchHead),
            revision: "diffrev_branch",
            head: WireDiffHead(state: "commit", oid: headOID),
            indexSummary: "index_branch", complete: true, truncation: nil, omissions: []
        )

        return [
            StubServer.StubDiffTarget(
                entry: workingEntry, observation: workingObs,
                files: [readmeSummary, appSummary],
                hunksByPath: ["README.md": readmeHunks, "Sources/App.swift": appHunks]
            ),
            StubServer.StubDiffTarget(
                entry: branchEntry, observation: branchObs,
                files: [branchSummary],
                hunksByPath: ["Sources/BranchFile.swift": branchHunks]
            ),
        ]
    }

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
