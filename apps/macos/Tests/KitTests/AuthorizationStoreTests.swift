import AppKit
import Foundation
import Testing
@testable import Kit

/// A session server that records interaction responses.
private actor AuthorizingClient: ComposerClient {
    nonisolated let serverID = "test"
    nonisolated let isDemo = false
    let catalog: [SessionExcerpt]
    private(set) var responses: [(session: String, value: String?)] = []
    private var receivers: [String: @Sendable (SessionExcerpt) async -> Void] = [:]
    init(_ catalog: [SessionExcerpt]) { self.catalog = catalog }
    func sessions() async throws -> [SessionExcerpt] { catalog }
    func snapshot(_ id: String) async throws -> SessionExcerpt { catalog.first { $0.id == id }! }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {
        receivers[id] = receive
        while !Task.isCancelled { try await Task.sleep(for: .seconds(1)) }
    }
    func ready(_ id: String) -> Bool { receivers[id] != nil }
    func emit(_ value: SessionExcerpt) async { await receivers[value.id]?(value) }
    func models() async throws -> [WireModelCapability] { [] }
    func files(_ session: String) async throws -> [String] { [] }
    func configure(_ session: String, input: WireConfigureSessionInput) async throws -> WireConfigureSessionResult { throw ClientError.http(409) }
    func upload(_ session: String, filename: String, data: Data) async throws -> WireAttachmentInfo { throw ClientError.http(503) }
    func resolveAttachments(_ session: String, ids: [String]) async throws -> WireAttachmentResolution { .init(attachments: [], missingAttachmentIds: ids) }
    private var failures = 0
    func failNext() { failures += 1 }
    func respond(_ session: String, input: WireInteractionResponse) async throws {
        if failures > 0 { failures -= 1; throw ClientError.http(503) }
        responses.append((session, input.value))
    }
}

@MainActor struct AuthorizationStoreTests {
    private let page = URL(string: "https://auth.example.com/authorize?state=s1")!
    private let callback = URL(string: "http://127.0.0.1:53173/mcp/callback?code=c&state=s1")!

    private func session(_ id: String, authorizing: Bool = false, port: UInt16 = 53173) -> SessionExcerpt {
        var session = SessionExcerpt(id: id, title: id, sourceTitle: "Test", model: "model", thinking: "high", workspace: "Test", date: "",
                                     messages: [TranscriptMessage(id: "message", role: "assistant", text: "Connecting", tools: [])])
        if authorizing {
            session.pendingInteractions = [WireInteractionRequest(id: "interaction_authorize", sessionId: id, turnId: "t", toolCallId: "c",
                kind: .value4, title: "Authorize the docs MCP server", url: page.absoluteString,
                redirectUri: "http://127.0.0.1:\(port)/mcp/callback", createdAt: "2026-10-12T00:00:00Z")]
        }
        return session
    }

    /// A store attached to the first session, which asks for authorization.
    private func authorizing(_ ids: [String] = ["a"], port: UInt16 = 53173) async throws -> (SessionStore, AuthorizingClient, FakeBrowserEngines) {
        // A new request asks for the Dock's attention through the app.
        _ = NSApplication.shared
        let catalog = ids.map { session($0) }
        let client = AuthorizingClient(catalog)
        let store = SessionStore(fixture: Fixture(sessions: catalog), client: client)
        let engines = FakeBrowserEngines()
        store.ui.workspace.makeBrowserEngine = engines.make
        store.attach()
        try await eventually { await client.ready("a") }
        await client.emit(session("a", authorizing: true, port: port))
        return (store, client, engines)
    }

    @Test func anAuthorizationRequestOpensItsPageOnce() async throws {
        let (store, _, engines) = try await authorizing()
        defer { store.detach() }
        let workspace = store.ui.workspace
        let flow = try #require(store.dockedInteraction)

        store.openAuthorizationOnce(flow)
        let pane = try #require(workspace.selected)
        #expect(workspace.browser(pane)?.url == page)
        #expect(workspace.root.tiles.count == 2)
        #expect(engines.made.count == 1)

        // Once closed, the page opens again only from the dock.
        workspace.close(pane)
        store.openAuthorizationOnce(flow)
        #expect(workspace.root.tiles.count == 1)
        #expect(engines.made.count == 1)
    }

    @Test func thePagesRedirectAnswersTheRequestAndClosesThePage() async throws {
        let (store, client, engines) = try await authorizing()
        defer { store.detach() }
        let workspace = store.ui.workspace
        store.openAuthorizationOnce(try #require(store.dockedInteraction))

        #expect(!engines.made[0].navigate(callback))
        try await eventually { await client.responses.count == 1 }
        #expect(await client.responses.map(\.session) == ["a"])
        #expect(await client.responses.map(\.value) == [callback.absoluteString])
        try await eventually { workspace.root.tiles.count == 1 }
        #expect(workspace.panes == [.conversation])
    }

    @Test func aRedirectAnswersItsOwnSessionWhileAnotherIsShown() async throws {
        let (store, client, engines) = try await authorizing(["a", "b"])
        defer { store.detach() }
        store.openAuthorizationOnce(try #require(store.dockedInteraction))
        store.select("b")
        #expect(store.selectedID == "b")

        #expect(!engines.made[0].navigate(callback))
        try await eventually { await client.responses.count == 1 }
        #expect(await client.responses.map(\.session) == ["a"])
        #expect(await client.responses.map(\.value) == [callback.absoluteString])
    }

    @Test func aRequestResolvedElsewhereLetsThePageLoadItsRedirect() async throws {
        let (store, client, engines) = try await authorizing()
        defer { store.detach() }
        let workspace = store.ui.workspace
        store.openAuthorizationOnce(try #require(store.dockedInteraction))
        let pane = try #require(workspace.selected)
        await client.emit(session("a"))
        #expect(store.interactions.isEmpty)

        #expect(engines.made[0].navigate(callback))
        #expect(workspace.browser(pane)?.url == callback)
        #expect(await client.responses.isEmpty)
    }

    @Test func anotherBrowsersRedirectAnswersTheRequestAndClosesKitsPage() async throws {
        let port = try await LoopbackPort.free()
        let (store, client, engines) = try await authorizing(port: port)
        defer { store.detach(); store.stop(); withExtendedLifetime(engines) {} }
        let flow = try #require(store.dockedInteraction)
        store.openAuthorizationOnce(flow)
        #expect(store.ui.workspace.root.tiles.count == 2)

        let redirect = URL(string: "http://127.0.0.1:\(port)/mcp/callback?code=c&state=s1")!
        #expect(try await LoopbackPort.get(redirect.absoluteString).1 == LoopbackRedirectReceiver.page)
        try await eventually { await client.responses.count == 1 }
        #expect(await client.responses.map(\.value) == [redirect.absoluteString])
        #expect(store.ui.workspace.panes == [.conversation])
        #expect(store.authorizationListener.unavailable == nil)
    }

    @Test func aTakenAddressLeavesTheSignInToKitsBrowser() async throws {
        let port = try await LoopbackPort.free()
        let redirect = URL(string: "http://127.0.0.1:\(port)/mcp/callback?code=c&state=s1")!
        let taken = try #require(try await LoopbackPort.bind(port, keep: true))
        defer { taken.cancel() }
        let (store, client, engines) = try await authorizing(port: port)
        defer { store.detach(); store.stop() }
        let flow = try #require(store.dockedInteraction)
        store.openAuthorizationOnce(flow)
        try await eventually { store.authorizationListener.unavailable === flow }

        #expect(!engines.made[0].navigate(redirect))
        try await eventually { await client.responses.count == 1 }
    }

    @Test func aRequestSettledElsewhereStopsListening() async throws {
        let port = try await LoopbackPort.free()
        let (store, client, engines) = try await authorizing(port: port)
        defer { store.detach(); store.stop(); withExtendedLifetime(engines) {} }
        store.openAuthorizationOnce(try #require(store.dockedInteraction))
        #expect(store.authorizationListener.flow != nil)
        await client.emit(session("a"))
        #expect(store.authorizationListener.flow == nil)
    }

    @Test func aRedirectThatCouldNotBeSentIsSentAgain() async throws {
        let (store, client, engines) = try await authorizing()
        defer { store.detach(); store.stop() }
        let flow = try #require(store.dockedInteraction)
        store.openAuthorizationOnce(flow)
        await client.failNext()
        #expect(!engines.made[0].navigate(callback))
        try await eventually { flow.error != nil }
        #expect(flow.holdsRedirect)

        store.finishInteraction(cancelled: false, expected: flow)
        try await eventually { await client.responses.count == 1 }
        #expect(await client.responses.map(\.value) == [callback.absoluteString])
    }
}
