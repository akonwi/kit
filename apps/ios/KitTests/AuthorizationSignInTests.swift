import Foundation
import KitClient
import KitConversationUI
import Testing
import UIKit
@testable import Kit

/// Signs in over a real loopback connection, with a stand-in for the page.
@MainActor @Suite(.serialized)
struct AuthorizationSignInTests {
    final class Browser: AuthorizationBrowser {
        private(set) var pages: [URL] = []
        private(set) var closes = 0
        private var ended: ((Bool) -> Void)?
        func open(_ url: URL, ended: @escaping (Bool) -> Void) { pages.append(url); self.ended = ended }
        func close() { closes += 1; end() }
        func end(shown: Bool = true) { let ended = ended; self.ended = nil; ended?(shown) }
    }

    /// Reports a redirect instead of following it.
    final class Unfollowed: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    static let port = 53917
    static let callback = "http://127.0.0.1:\(port)/mcp/callback"

    static func request(_ id: String = "a") -> WireInteractionRequest {
        WireInteractionRequest(id: "interaction_" + id, sessionId: "s", kind: .init(rawValue: "authorize")!, title: "Authorize the linear MCP server",
                               url: "https://linear.app/authorize?state=expected", redirectUri: callback, createdAt: "2026-10-30T10:00:00Z")
    }

    /// Every page opened, each in a browser of its own.
    @MainActor final class Browsers {
        private(set) var all: [Browser] = []
        var pages: [URL] { all.flatMap(\.pages) }
        var closes: Int { all.reduce(0) { $0 + $1.closes } }
        func make() -> Browser { all.append(Browser()); return all.last! }
        func end(shown: Bool = true) { all.last?.end(shown: shown) }
    }

    let browser = Browsers()
    let client = FakeActionsClient()

    func interactions() -> SessionInteractions {
        let browser = browser
        let interactions = SessionInteractions(session: "s", client: client, holdWindow: .seconds(60),
                                               signIn: AuthorizationSignIn { browser.make() })
        interactions.live = true
        interactions.reconcile(SessionInteractionsTests.snapshot([Self.request()]))
        return interactions
    }

    func open(_ interactions: SessionInteractions) async throws -> InteractionFlow {
        let flow = try #require(interactions.docked), count = browser.pages.count
        interactions.signIn(to: flow)
        await SessionInteractionsTests.wait { browser.pages.count == count + 1 }
        return flow
    }

    func visit(_ address: String) async throws -> HTTPURLResponse {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(for: URLRequest(url: URL(string: address)!, timeoutInterval: 5), delegate: Unfollowed())
        return try #require(response as? HTTPURLResponse)
    }

    @Test func theRedirectAnswersTheRequestOnceAndReturnsToKit() async throws {
        let interactions = interactions()
        let flow = try await open(interactions)
        #expect(browser.pages == [URL(string: "https://linear.app/authorize?state=expected")!])
        #expect(interactions.signingIn(flow))
        let reply = try await visit(Self.callback + "?code=granted&state=expected")
        #expect(reply.statusCode == 302)
        #expect(reply.value(forHTTPHeaderField: "Location") == "kit-authorized://done")
        await SessionInteractionsTests.wait { client.responses.count == 1 }
        #expect(client.responses.first?.requestId == "interaction_a")
        #expect(client.responses.first?.value == Self.callback + "?code=granted&state=expected")
        await #expect(throws: (any Error).self) { try await visit(Self.callback + "?code=again&state=expected") }
        #expect(client.responses.count == 1)
    }

    @Test func anotherAddressOrStateIsRefusedAndTheSignInGoesOn() async throws {
        let interactions = interactions()
        let flow = try await open(interactions)
        for address in ["?code=x&state=other", "?code=x", "/more?code=x&state=expected"] {
            #expect(try await visit(Self.callback + address).statusCode == 404)
        }
        #expect(interactions.signingIn(flow))
        #expect(client.responses.isEmpty)
        #expect(try await visit(Self.callback + "?code=granted&state=expected").statusCode == 302)
        await SessionInteractionsTests.wait { client.responses.count == 1 }
    }

    @Test func closingThePageLeavesTheRequestToContinueAgain() async throws {
        let interactions = interactions()
        let flow = try await open(interactions)
        browser.end()
        #expect(!interactions.signingIn(flow))
        #expect(interactions.docked === flow)
        #expect(flow.error == nil)
        #expect(client.responses.isEmpty)
        _ = try await open(interactions)
        #expect(try await visit(Self.callback + "?code=granted&state=expected").statusCode == 302)
        await SessionInteractionsTests.wait { client.responses.count == 1 }
    }

    @Test func aRequestAnsweredElsewhereClosesItsPageAndIgnoresALateRedirect() async throws {
        let interactions = interactions()
        _ = try await open(interactions)
        interactions.reconcile(SessionInteractionsTests.snapshot([]))
        #expect(browser.closes == 1)
        await #expect(throws: (any Error).self) { try await visit(Self.callback + "?code=late&state=expected") }
        #expect(client.responses.isEmpty)
    }

    @Test func aRedirectReceivedOfflineIsSentWhenTheStreamReturns() async throws {
        let interactions = interactions()
        let flow = try await open(interactions)
        interactions.live = false
        _ = try await visit(Self.callback + "?code=granted&state=expected")
        await SessionInteractionsTests.wait { browser.pages.count == 1 && interactions.signingIn(flow) }
        // As the feed does: live, then the snapshot that came with it.
        interactions.live = true
        #expect(client.responses.isEmpty)
        interactions.reconcile(SessionInteractionsTests.snapshot([Self.request()]))
        await SessionInteractionsTests.wait { client.responses.count == 1 }
    }

    @Test func aRedirectReceivedOfflineIsDroppedIfTheRequestWasSettled() async throws {
        let interactions = interactions()
        _ = try await open(interactions)
        interactions.live = false
        _ = try await visit(Self.callback + "?code=granted&state=expected")
        interactions.live = true
        interactions.reconcile(SessionInteractionsTests.snapshot([Self.request("b")]))
        await SessionComposerTests.settle()
        #expect(client.responses.isEmpty)
    }

    @Test func aRefusedSignInSaysSoAndCanBeTriedAgain() async throws {
        let interactions = interactions()
        let flow = try await open(interactions)
        _ = try await visit(Self.callback + "?error=access_denied&state=expected")
        await SessionInteractionsTests.wait { flow.error == "The sign-in wasn’t approved." }
        #expect(client.responses.isEmpty)
        #expect(!interactions.signingIn(flow))
        _ = try await open(interactions)
        #expect(flow.error == nil)
    }

    @Test func anAnswerTheServerRefusesForgetsTheRedirect() async throws {
        client.respondError = ClientError.http(503)
        let interactions = interactions()
        let flow = try await open(interactions)
        _ = try await visit(Self.callback + "?code=granted&state=expected")
        await SessionInteractionsTests.wait { flow.error == ClientError.http(503).localizedDescription }
        #expect(flow.answers[0].text == "")
        #expect(!flow.submitting && !interactions.signingIn(flow))
    }

    @Test func anAddressInUseSaysSoWithoutOpeningThePage() async throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(Self.port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        func take() -> Bool {
            withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            } }
        }
        // The test before may have only just let it go.
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        for _ in 0..<50 { if take() { break }; try await Task.sleep(for: .milliseconds(100)) }
        try #require(listen(descriptor, 1) == 0)
        let interactions = interactions()
        let flow = try #require(interactions.docked)
        interactions.signIn(to: flow)
        await SessionInteractionsTests.wait { flow.error == "Another app is using the address this sign-in returns to. Close it, then try again." }
        #expect(browser.pages.isEmpty)
        #expect(!interactions.signingIn(flow))
    }

    @Test func aPageThatCannotOpenSaysSo() async throws {
        let interactions = interactions()
        let flow = try await open(interactions)
        browser.end(shown: false)
        #expect(flow.error == "Kit couldn’t open the sign-in page.")
        #expect(!interactions.signingIn(flow))
    }

    /// A connection of its own, to send a request in pieces.
    func connect() throws -> FileHandle {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(Self.port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        try #require(withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        } } == 0)
        return handle
    }

    @Test func aRequestUnderWayWhenTheAppComesBackIsStillReceived() async throws {
        let interactions = interactions()
        _ = try await open(interactions)
        let connection = try connect()
        try connection.write(contentsOf: Data("GET /mcp/callback?code=granted&state=expected HTTP/1.1\r\nHost: 127.0.".utf8))
        await SessionComposerTests.settle()
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await SessionComposerTests.settle()
        #expect(client.responses.isEmpty)
        try connection.write(contentsOf: Data("0.1:\(Self.port)\r\n\r\n".utf8))
        await SessionInteractionsTests.wait { client.responses.count == 1 }
    }

    @Test func leavingTheSessionClosesThePageAndStopsListening() async throws {
        var interactions: SessionInteractions? = interactions()
        _ = try await open(try #require(interactions))
        interactions = nil
        await SessionInteractionsTests.wait { browser.closes == 1 }
        await #expect(throws: (any Error).self) { try await visit(Self.callback + "?code=late&state=expected") }
        #expect(client.responses.isEmpty)
    }

    @Test func comingBackToTheAppStillReceivesTheRedirect() async throws {
        let interactions = interactions()
        _ = try await open(interactions)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(try await visit(Self.callback + "?code=granted&state=expected").statusCode == 302)
        await SessionInteractionsTests.wait { client.responses.count == 1 }
        #expect(browser.pages.count == 1)
    }

    @Test(arguments: [
        ("GET /cb?state=s HTTP/1.1\r\nHost: 127.0.0.1:9", "http://127.0.0.1:9/cb?state=s"),
        ("POST /cb?state=s HTTP/1.1\r\nHost: 127.0.0.1:9", nil),
        ("GET /cb?state=s HTTP/1.1\r\nHost: evil.example:9", nil),
        ("GET /cb?state=s HTTP/1.1", nil),
        ("GET /cb?state=s HTTP/1.1\r\nHost: 127.0.0.1:9\r\nHost: evil.example", nil),
        ("GET http://evil.example/cb HTTP/1.1\r\nHost: 127.0.0.1:9", nil),
    ]) func onlyAGetOfTheCallbacksHostIsRead(head: String, expected: String?) {
        #expect(AuthorizationCallbackListener.requested(Data(head.utf8), at: URL(string: "http://127.0.0.1:9/cb")!)?.absoluteString == expected)
    }
}
