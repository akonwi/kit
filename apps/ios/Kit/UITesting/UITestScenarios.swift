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

    private static func timestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
#endif
