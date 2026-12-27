import Foundation
import OpenAPIRuntime
import OSLog
import Synchronization

private struct ChildTranscriptCursorUnavailable: Error {}
import CryptoKit

/// Refuse redirects rather than forwarding a bearer token to another endpoint.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Keeps the live annotation preview private until the adjacent submission event resolves it.
public struct LiveAnnotationGate {
    private var candidateTurn: String?
    public private(set) var releasedOrdinaryCandidate = false

    public init() {}

    /// Whether a possible annotation preview is held back from publication.
    public var holding: Bool { candidateTurn != nil }

    public mutating func shouldPublish(_ events: [WireSessionEvent]) -> Bool {
        releasedOrdinaryCandidate = false
        for event in events {
            switch event.kind.rawValue {
            case "user.message.added":
                candidateTurn = event.text == "Annotations" && (event.content?.isEmpty ?? true) ? event.turnId : nil
            case "annotation.submitted":
                candidateTurn = nil
            default:
                // A normal message whose text happens to be "Annotations" is
                // released when the next event isn't a submission.
                if candidateTurn != nil { releasedOrdinaryCandidate = true }
                candidateTurn = nil
            }
        }
        return candidateTurn == nil
    }
}

public struct LocalDaemonRegistry: Decodable {
    public let registryVersion: Int
    public let protocolVersion: Int
    public let kitVersion: String
    public let url: String
    public let instanceId: String
    public let pid: Int

    /// The versions a registry of any format may still state, to tell a
    /// server of another protocol from a malformed one.
    public struct Versions: Decodable {
        public let registryVersion: Int?
        public let protocolVersion: Int?
        public let kitVersion: String?
        public let url: String?

        /// The mismatch this app has with the server the registry names, if
        /// the registry states a protocol.
        public var incompatibility: ClientError? {
            guard let protocolVersion,
                  let reason = DaemonCompatibility.mismatch(clientProtocol: kitWireVersion, daemonProtocol: protocolVersion)
            else { return nil }
            return .incompatibleDaemon(daemonVersion: kitVersion ?? "unknown", appProtocol: kitWireVersion,
                                       daemonProtocol: protocolVersion, reason: reason)
        }

        /// The mismatch with the registry's server, once a server answers at
        /// its address; a registry left behind by a stopped server names none.
        public func incompatibility(token: String, serverID: String) async -> ClientError? {
            guard let incompatibility, let url, let endpoint = URL(string: url),
                  let probe = try? HTTPClient(endpoint: endpoint, token: token, instance: "probe", serverID: serverID,
                                              requestTimeout: HTTPClient.probeTimeout),
                  await probe.answers() else { return nil }
            return incompatibility
        }

    public init(registryVersion: Int?, protocolVersion: Int?, kitVersion: String?, url: String?) {
        self.registryVersion = registryVersion
        self.protocolVersion = protocolVersion
        self.kitVersion = kitVersion
        self.url = url
    }
    }

    public init(registryVersion: Int, protocolVersion: Int, kitVersion: String, url: String, instanceId: String, pid: Int) {
        self.registryVersion = registryVersion
        self.protocolVersion = protocolVersion
        self.kitVersion = kitVersion
        self.url = url
        self.instanceId = instanceId
        self.pid = pid
    }
}

/// The health report, decoded leniently: a server of another protocol may
/// add or omit fields, and must still be identified as incompatible rather
/// than malformed.
public struct LocalDaemonHealth: Decodable {
    public let instanceId: String
    public let protocolVersion: Int
    public let kitVersion: String
    public let pid: Int
    public let databaseReady: Bool
    public var serverId: String? = nil
    public var machineId: String? = nil
    public var home: String? = nil

    public init(instanceId: String, protocolVersion: Int, kitVersion: String, pid: Int, databaseReady: Bool, serverId: String? = nil, machineId: String? = nil, home: String? = nil) {
        self.instanceId = instanceId
        self.protocolVersion = protocolVersion
        self.kitVersion = kitVersion
        self.pid = pid
        self.databaseReady = databaseReady
        self.serverId = serverId
        self.machineId = machineId
        self.home = home
    }
}

/// Who a verified, compatible server is.
public struct ServerIdentity: Equatable, Sendable {
    /// Identifies the server's Kit home across restarts.
    public let id: String
    /// Identifies the running server process.
    public let instance: String
    public let kitVersion: String
    public let protocolVersion: Int
    /// The Kit-scoped identifier of the server's machine.
    public let machine: String
    /// The server user's home directory, for presenting server paths.
    public let home: String

    public static func validID(_ value: String) -> Bool {
        let prefix = "server_"
        return value.hasPrefix(prefix) && lowercaseHex(value.utf8.dropFirst(prefix.utf8.count), count: 32)
    }

    public static func validMachine(_ value: String) -> Bool {
        lowercaseHex(value.utf8[...], count: 64)
    }

    /// Exactly `count` ASCII lowercase hex digits, as the server writes them.
    private static func lowercaseHex(_ bytes: Substring.UTF8View, count: Int) -> Bool {
        bytes.count == count && bytes.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    public static func validHome(_ value: String) -> Bool {
        guard value.hasPrefix("/"), value.utf8.count <= 4096,
              !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return false }
        return value == "/" || (!value.hasSuffix("/") && !value.split(separator: "/", omittingEmptySubsequences: false)
            .dropFirst().contains { $0.isEmpty || $0 == "." || $0 == ".." })
    }

    public init(id: String, instance: String, kitVersion: String, protocolVersion: Int, machine: String, home: String) {
        self.id = id
        self.instance = instance
        self.kitVersion = kitVersion
        self.protocolVersion = protocolVersion
        self.machine = machine
        self.home = home
    }
}

public final class HTTPClient: ScratchpadClient, TerminalClient, DiffClient, AnnotationClient, SubagentDismissalClient, SubagentConfigurationClient, SubagentMessagingClient, BashClient, TranscriptPagingClient, SubagentStreamingClient, SessionMutationClient, SessionCreationClient, SessionNamingClient, SessionDirectoryClient, SessionReloadClient, SessionCompactionClient, PromptCommandClient, PluginCommandClient, PluginNotificationClient, ClientPluginHostingClient, SessionDeletionClient, SessionDeletionWatchingClient, SessionCatalogWatchingClient, SessionDisposalClient, SessionActivityClient, SessionAttentionClient, SessionForkClient, ComposerClient, AttachmentClient, FileDownloadClient, BackgroundTaskClient {
    public let serverID: String
    public let isDemo = false
    public let endpoint: URL
    private let token: String
    private let instance: String
    private let session: URLSession
    private let api: Client
    /// Requests that suggest the server has changed since it was verified.
    public let failures = TransportFailures()
    /// The latest turns this client started with no attachments, whose
    /// stored message a watch needn't read for them.
    private let plainTurns = Mutex<[String]>([])
    /// How many plain turns are remembered.
    private static let plainTurnLimit = 32

    /// How long a request may wait for more data before failing.
    public static let requestTimeout: TimeInterval = 45

    /// How soon after a watch attaches a resync counts as rapid. A watch
    /// resynced rapidly more than three times in a row reports a
    /// connection failure.
    public static let rapidResyncWindow: Duration = .seconds(5)
    private let rapidResyncWindow: Duration

    /// A client for the server at `endpoint`. Only a loopback HTTP endpoint
    /// is accepted unless `remote` is set, which allows any HTTP(S) origin,
    /// as a served server's saved URL is.
    public init(endpoint: URL, token: String, instance: String, serverID: String, remote: Bool = false,
         configuration: URLSessionConfiguration = .ephemeral,
         requestTimeout: TimeInterval = HTTPClient.requestTimeout,
         rapidResyncWindow: Duration = HTTPClient.rapidResyncWindow) throws {
        guard remote ? Self.validOrigin(endpoint) : Self.validLoopback(endpoint),
              !token.isEmpty, !instance.isEmpty else { throw ClientError.invalidEndpoint }
        self.endpoint = endpoint; self.token = token; self.instance = instance; self.serverID = serverID
        self.rapidResyncWindow = rapidResyncWindow
        let configuration = configuration.copy() as! URLSessionConfiguration
        // A loopback server is never reached through a proxy.
        if !remote { configuration.connectionProxyDictionary = [:] }
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = .infinity
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        self.session = session
        api = Client(serverURL: endpoint, transport: OpenAPITransport(endpoint: endpoint, token: token, instance: instance,
                                                                       session: session, failures: failures))
    }

    private static func validLoopback(_ endpoint: URL) -> Bool {
        endpoint.scheme == "http" && ["127.0.0.1", "::1", "[::1]"].contains(endpoint.host ?? "") && endpoint.port != nil
            && validOrigin(endpoint)
    }

    /// An HTTP(S) origin: a scheme, a host, and an optional port.
    public static func validOrigin(_ endpoint: URL) -> Bool {
        ["http", "https"].contains(endpoint.scheme ?? "") && !(endpoint.host ?? "").isEmpty
            && endpoint.user == nil && endpoint.password == nil && endpoint.query == nil && endpoint.fragment == nil
            && (endpoint.path.isEmpty || endpoint.path == "/")
    }

    // URLSession retains its connections until explicitly invalidated, including
    // abandoned SSE requests. ServerClient creates a transport per operation,
    // or for a served server reuses one until the server must be verified again.
    deinit { session.invalidateAndCancel() }

    /// The server of the app's own Kit home.
    public static func local() async throws -> HTTPClient {
        try await discover(home: DevHomeResolver.resolve(), serverID: ServerClient.localID)
    }

    /// Finds the server of a Kit home on this Mac through its discovery
    /// files and verifies it.
    public static func discover(home: URL, serverID: String) async throws -> HTTPClient {
        try await handshake(home: home, serverID: serverID).client
    }

    /// Finds the server of a Kit home on this Mac through its discovery
    /// files, verifies it, and reports who it is.
    public static func handshake(home: URL, serverID: String) async throws -> (client: HTTPClient, identity: ServerIdentity) {
        // Discovery is read-only. Starting a daemon remains owned by Kit's CLI.
        let root = home.appendingPathComponent("run")
        let data: Data
        let token: String
        do {
            data = try Data(contentsOf: root.appendingPathComponent("server.json"))
            token = try String(contentsOf: root.appendingPathComponent("server.token"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError {
                throw ClientError.noDaemon
            }
            let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
            throw ClientError.discovery(cause.localizedDescription)
        }
        let versions = try? JSONDecoder().decode(LocalDaemonRegistry.Versions.self, from: data)
        // A registry of another format may belong to a running server of another protocol.
        if let format = versions?.registryVersion, format != 1 {
            throw await versions?.incompatibility(token: token, serverID: serverID) ?? ClientError.incompatible
        }
        let registry: LocalDaemonRegistry
        do { registry = try JSONDecoder().decode(LocalDaemonRegistry.self, from: data) }
        catch {
            let failure = ClientError.discovery(error.localizedDescription)
            throw await versions?.incompatibility(token: token, serverID: serverID) ?? failure
        }
        guard let url = URL(string: registry.url), registry.pid > 0 else { throw ClientError.invalidEndpoint }
        let client = try HTTPClient(endpoint: url, token: token, instance: registry.instanceId, serverID: serverID)
        let health: LocalDaemonHealth
        do { health = try await client.health() }
        catch ClientError.invalidPayload {
            // Health this app can't read, from a server the registry says
            // speaks another protocol, is that server's.
            throw versions?.incompatibility ?? ClientError.invalidPayload
        }
        return (client, try validateDiscovery(registry: registry, health: health))
    }

    /// Reaches a served server at its saved URL with a device token,
    /// verifies it, and reports who it is. A token the server refuses means
    /// this Mac has to pair with it again.
    public static func handshake(url: URL, token: String, serverID: String) async throws -> (client: HTTPClient, identity: ServerIdentity) {
        guard validOrigin(url) else { throw ClientError.invalidEndpoint }
        let health = try await remoteHealth(url: url, token: token)
        let identity = try validate(health)
        let client = try HTTPClient(endpoint: url, token: token, instance: health.instanceId, serverID: serverID, remote: true)
        return (client, identity)
    }

    #if os(macOS)
    /// Reaches a server on an SSH host through its forward, verifies that it
    /// is the run the host's status report described, and reports who it is.
    public static func handshake(tunnel endpoint: SSHHost.Endpoint, serverID: String) async throws -> (client: HTTPClient, identity: ServerIdentity) {
        let report = endpoint.report
        let registry = LocalDaemonRegistry(registryVersion: 1, protocolVersion: report.protocolVersion, kitVersion: report.kitVersion,
                                           url: endpoint.url.absoluteString, instanceId: report.instanceId, pid: report.pid)
        let client = try HTTPClient(endpoint: endpoint.url, token: report.token, instance: report.instanceId, serverID: serverID)
        return (client, try validateDiscovery(registry: registry, health: try await client.health()))
    }
    #endif

    /// The health of a served server, which tells this app its instance.
    private static func remoteHealth(url: URL, token: String) async throws -> LocalDaemonHealth {
        var request = URLRequest(url: url.appendingPathComponent("v1/health"), timeoutInterval: probeTimeout * 2)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw ClientError.invalidPayload }
        // The server is on the network, so its answer is read only up to the bound.
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            guard data.count <= 64 * 1024 else { throw ClientError.oversized }
        }
        if response.statusCode == 401 {
            let failure = try? JSONDecoder().decode(ErrorEnvelope.self, from: data)
            throw ClientError.needsPairing(failure?.error.code == "credential_expired" ? .expired : .refused)
        }
        guard response.statusCode == 200 else { throw ClientError.http(response.statusCode) }
        do { return try JSONDecoder().decode(LocalDaemonHealth.self, from: data) }
        catch { throw ClientError.invalidPayload }
    }

    private struct ErrorEnvelope: Decodable {
        struct Body: Decodable { let code: String }
        let error: Body
    }

    /// Redeems a pairing code with the server at `url`, an HTTP(S) origin,
    /// for a device token naming this Mac `deviceName`. It sends no credential.
    public static func redeemPairing(url: URL, code: String, deviceName: String) async throws -> String {
        guard validOrigin(url) else { throw ClientError.invalidEndpoint }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let api = Client(serverURL: url, transport: OpenAPITransport(endpoint: url, token: "", instance: "", session: session))
        let output: Operations.RedeemPairing.Output
        do { output = try await api.redeemPairing(body: .json(.init(code: code, deviceName: deviceName))) }
        catch let error as OpenAPIRuntime.ClientError { throw error.underlyingError }
        switch output {
        case .created(let response):
            let result = try response.body.json
            guard isDeviceToken(result.token) else { throw ClientError.invalidPayload }
            return result.token
        case .unauthorized: throw PairingError.codeRefused
        case .tooManyRequests: throw PairingError.rateLimited
        case .badRequest: throw PairingError.invalidLink
        case .forbidden: throw ClientError.http(403)
        case .conflict: throw ClientError.http(409)
        case .contentTooLarge: throw ClientError.http(413)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .internalServerError: throw ClientError.http(500)
        case .undocumented(let status, _): throw ClientError.http(status)
        }
    }

    /// Issues a pairing code another device redeems, with the URLs the
    /// server says it is served at.
    public func createPairing() async throws -> PairingCode {
        let output = try await generatedOperation { try await api.createPairing(headers: .init(xKitInstanceID: instance)) }
        guard case .created(let response) = output else { throw Self.statusFailure(output) }
        let code = try response.body.json
        guard PairingLink.validCode(code.code), let expires = PairingCode.date(code.expiresAt) else { throw ClientError.invalidPayload }
        let urls = (code.urls ?? []).filter { SavedServer.canonicalURL($0) != nil }
        return PairingCode(code: code.code, expiresAt: expires, urls: urls)
    }

    /// How long a probe waits for a server to answer.
    public static let probeTimeout: TimeInterval = 5

    /// Whether a server answers health, whatever its report says. Only the
    /// response's head is read, within the probe timeout.
    public func answers() async -> Bool {
        guard var request = try? request("v1/health") else { return false }
        request.setValue(nil, forHTTPHeaderField: "X-Kit-Protocol-Version")
        request.setValue(nil, forHTTPHeaderField: "X-Kit-Instance-ID")
        let session = session
        let probe = Task { try await session.bytes(for: request).1 }
        let deadline = Task {
            try await Task.sleep(for: .seconds(Self.probeTimeout))
            probe.cancel()
        }
        defer { deadline.cancel() }
        guard let response = try? await probe.value else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Reads health without the generated schema, which rejects fields it
    /// doesn't know, so a server of another protocol is still identified.
    private func health() async throws -> LocalDaemonHealth {
        var request = try request("v1/health")
        request.setValue(nil, forHTTPHeaderField: "X-Kit-Protocol-Version")
        let (data, response) = try await session.data(for: request)
        try check(response)
        guard data.count <= 64 * 1024 else { throw ClientError.oversized }
        do { return try JSONDecoder().decode(LocalDaemonHealth.self, from: data) }
        catch { throw ClientError.invalidPayload }
    }

    /// Checks health against the discovery registry, then compatibility, and
    /// only then the identity fields, so a server of another protocol is
    /// reported as incompatible rather than malformed.
    @discardableResult
    public static func validateDiscovery(registry: LocalDaemonRegistry, health: LocalDaemonHealth) throws -> ServerIdentity {
        guard health.instanceId == registry.instanceId, health.pid == registry.pid,
              health.protocolVersion == registry.protocolVersion,
              health.kitVersion == registry.kitVersion else { throw ClientError.invalidPayload }
        return try validate(health)
    }

    /// Checks a server's health for compatibility, then its identity fields.
    public static func validate(_ health: LocalDaemonHealth) throws -> ServerIdentity {
        if let reason = DaemonCompatibility.mismatch(clientProtocol: kitWireVersion, daemonProtocol: health.protocolVersion) {
            throw ClientError.incompatibleDaemon(daemonVersion: health.kitVersion, appProtocol: kitWireVersion,
                                                 daemonProtocol: health.protocolVersion, reason: reason)
        }
        guard health.databaseReady else { throw ClientError.daemonNotReady }
        guard let id = health.serverId, ServerIdentity.validID(id),
              let machine = health.machineId, ServerIdentity.validMachine(machine),
              let home = health.home, ServerIdentity.validHome(home) else { throw ClientError.invalidPayload }
        return ServerIdentity(id: id, instance: health.instanceId, kitVersion: health.kitVersion,
                              protocolVersion: health.protocolVersion, machine: machine, home: home)
    }

    private func request(_ path: String, query: [URLQueryItem] = []) throws -> URLRequest {
        var parts = URLComponents(url: endpoint.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { parts.queryItems = query }
        guard let url = parts.url else { throw ClientError.invalidEndpoint }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(instance, forHTTPHeaderField: "X-Kit-Instance-ID")
        request.setValue(String(kitWireVersion), forHTTPHeaderField: "X-Kit-Protocol-Version")
        return request
    }

    private func generated<Source: Encodable, Destination: Decodable>(_ source: Source, as: Destination.Type) throws -> Destination {
        try JSONDecoder().decode(Destination.self, from: JSONEncoder().encode(source))
    }

    private func generatedOperation<Output>(_ operation: () async throws -> Output) async throws -> Output {
        do { return try await operation() }
        catch let error as OpenAPIRuntime.ClientError {
            if let failure = error.underlyingError as? ClientError { throw failure }
            if let status = error.response?.status.code {
                if (200..<300).contains(status) { throw ClientError.invalidPayload }
                throw ClientError.http(status)
            }
            throw error
        }
    }

    private func check(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { throw ClientError.invalidPayload }
        guard response.statusCode == 200 else { throw ClientError.http(response.statusCode) }
    }

    private func childTranscript(session id: String, conversation: String, before: String? = nil) async throws -> WireSubagentTranscript {
        guard [id, conversation].allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }) else { throw ClientError.invalidPayload }
        let output = try await api.getSubagentTranscript(path: .init(sessionID: id, conversationID: conversation), query: .init(before: before), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53))
        switch output {
        case .ok(let response):
            let result: WireSubagentTranscript = try generated(try response.body.json, as: WireSubagentTranscript.self)
            guard result.conversationId == conversation else { throw ClientError.invalidPayload }
            return result
        case .conflict(let response):
            if case .json(let payload) = response.body, case .transcriptCursorUnavailable = payload.error {
                throw ChildTranscriptCursorUnavailable()
            }
            throw ClientError.http(409)
        default:
            throw ClientError.invalidPayload
        }
    }

    public func subagentTranscript(session: String, conversation: String) async throws -> [TranscriptMessage] {
        var projection = SubagentStreamProjection()
        return try projection.project(await completeChildTranscript(session: session, conversation: conversation)).messages
    }

    private func completeChildTranscript(session id: String, conversation: String) async throws -> WireSubagentTranscript {
        do {
            return try await assembledChildTranscript(session: id, conversation: conversation)
        } catch is ChildTranscriptCursorUnavailable {
            return try await childTranscript(session: id, conversation: conversation)
        }
    }

    private func assembledChildTranscript(session id: String, conversation: String) async throws -> WireSubagentTranscript {
        var page = try await childTranscript(session: id, conversation: conversation)
        var messages = page.messages ?? []
        var guardCursor = UInt64.max
        while page.hasMoreMessages == true {
            guard let cursor = page.previousMessageCursor, let value = UInt64(cursor), value > 0, value < guardCursor else {
                throw ClientError.invalidPayload
            }
            guardCursor = value
            let older = try await childTranscript(session: id, conversation: conversation, before: cursor)
            let olderMessages = older.messages ?? []
            if let last = olderMessages.last?.sequence, let first = messages.first?.sequence, last >= first {
                throw ClientError.invalidPayload
            }
            messages = olderMessages + messages
            page = WireSubagentTranscript(conversationId: conversation, messages: messages,
                previousMessageCursor: older.previousMessageCursor, hasMoreMessages: older.hasMoreMessages)
        }
        return page
    }

    private func mergeChildTranscript(_ current: WireSubagentTranscript, newest: WireSubagentTranscript) -> WireSubagentTranscript {
        let currentMessages = current.messages ?? []
        let page = newest.messages ?? []
        guard let pageMin = page.first?.sequence, pageMin > 0, !currentMessages.isEmpty else { return newest }
        let prefix = currentMessages.filter { $0.sequence > 0 && $0.sequence < pageMin }
        guard !prefix.isEmpty else { return newest }
        let prefixIDs = Set(prefix.compactMap { $0.id.isEmpty ? nil : $0.id })
        guard page.allSatisfy({ $0.id.isEmpty || !prefixIDs.contains($0.id) }) else { return newest }
        return WireSubagentTranscript(conversationId: newest.conversationId, messages: prefix + page,
            previousMessageCursor: current.previousMessageCursor, hasMoreMessages: current.hasMoreMessages)
    }

    public func watchSubagent(session id: String, conversation: String,
                       receive: @escaping @Sendable (SubagentTranscriptUpdate) async -> Void) async throws {
        var projection = SubagentStreamProjection()
        var transcript = try await completeChildTranscript(session: id, conversation: conversation)
        var lastHistoryRead = Date.distantPast
        var resets = 0
        while !Task.isCancelled {
            let oldCursor = projection.cursor
            let oldStream = projection.stream
            let page: WireSubagentLiveEventPage
            do {
                let output = try await api.getSubagentEvents(path: .init(sessionID: id, conversationID: conversation), query: .init(stream: projection.stream, after: Int(projection.cursor)), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53))
                switch output {
                case .ok(let response): page = try generated(try response.body.json, as: WireSubagentLiveEventPage.self)
                case .notFound: throw ClientError.http(404)
                case .badRequest: throw ClientError.http(400)
                case .conflict: throw ClientError.http(409)
                case .tooManyRequests: throw ClientError.http(429)
                case .serviceUnavailable: throw ClientError.http(503)
                case .unauthorized: throw ClientError.http(401)
                case .forbidden: throw ClientError.http(403)
                case .misdirectedRequest: throw ClientError.http(421)
                case .upgradeRequired: throw ClientError.http(426)
                case .tooManyRequests: throw ClientError.http(429)
                case .internalServerError: throw ClientError.http(500)
                case .undocumented(let status, _): throw ClientError.http(status)
                }
            } catch ClientError.http(404) {
                // Journals are runtime-local; a retained conversation may have no journal after restart.
                transcript = try await completeChildTranscript(session: id, conversation: conversation)
                projection = SubagentStreamProjection()
                await receive(try projection.project(transcript))
                try await Task.sleep(for: .seconds(1))
                continue
            }
            guard try projection.accept(page) else {
                resets += 1
                guard resets <= 3 else { throw ClientError.invalidPayload }
                transcript = try await completeChildTranscript(session: id, conversation: conversation)
                lastHistoryRead = .distantPast
                continue
            }
            resets = 0
            let changed = oldCursor != projection.cursor || oldStream != projection.stream
            let boundary = (page.events ?? []).contains {
                $0.sequence > oldCursor && ["message.completed", "tool.started", "tool.completed", "turn.settled", "execution.settled"].contains($0.kind)
            }
            let refresh = oldStream.isEmpty || boundary || Date().timeIntervalSince(lastHistoryRead) >= 3
            if refresh {
                // Read history after boundaries so persisted completions win over replayed evidence.
                transcript = mergeChildTranscript(transcript, newest: try await childTranscript(session: id, conversation: conversation))
                lastHistoryRead = Date()
            }
            if changed || refresh {
                try Task.checkCancellation()
                await receive(try projection.project(transcript, refresh: refresh))
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        try Task.checkCancellation()
    }

    public func diffTargets(_ id: String) async throws -> WireDiffTargetCatalog {
        let workspaceOutput = try await api.getWorkspace(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53))
        guard case let .ok(workspaceResponse) = workspaceOutput else { throw WorkspaceFileError.unavailable }
        let workspace: WireWorkspaceRef = try generated(try workspaceResponse.body.json, as: WireWorkspaceRef.self)
        guard Self.validScratchpadSession(id), workspace.sessionId == id, workspace.state == "ready",
              let version = Operations.ListDiffTargets.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let input = Components.Schemas.ListDiffTargetsInput(workspaceId: workspace.workspaceId)
        let output = try await api.listDiffTargets(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(input))
        guard case let .ok(response) = output else { throw DiffReadError(code: DiffReadError.code(in: output)) }
        let result: WireDiffTargetCatalog = try generated(try response.body.json, as: WireDiffTargetCatalog.self)
        guard result.sessionId == id, result.workspaceId == workspace.workspaceId,
              let targets = result.targets, targets.count <= 42,
              Set(targets.map(\.targetId)).count == targets.count,
              targets.allSatisfy({ $0.targetId.hasPrefix("difftarget_") && $0.reference.hasPrefix("difftargetref_") && $0.reference.utf8.count <= 2048 && ["working_tree", "branch", "commit"].contains($0.kind) }) else { throw ClientError.invalidPayload }
        return result
    }

    public func observeDiff(_ id: String, input: WireObserveDiffInput) async throws -> WireWorkingTreePage {
        guard Self.validScratchpadSession(id), let version = Operations.ObserveDiff.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let body: Components.Schemas.ObserveDiffInput = try generated(input, as: Components.Schemas.ObserveDiffInput.self)
        let output = try await api.observeDiff(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body))
        guard case let .ok(response) = output else { throw DiffReadError(code: DiffReadError.code(in: output)) }
        let page: WireWorkingTreePage = try generated(try response.body.json, as: WireWorkingTreePage.self)
        try DiffValidation.observation(page.observation, session: id, target: input.expectedTargetId, revision: input.expectedTargetRevision)
        guard page.observation.target.workspaceId == input.workspaceId, let files = page.files, files.count <= 200,
              Set(files.map(\.path)).count == files.count else { throw ClientError.invalidPayload }
        try files.forEach(DiffValidation.file)
        try DiffValidation.cursor(page.nextCursor)
        return page
    }

    public func readDiff(_ id: String, input: WireReadFileDiffInput) async throws -> WireFileDiffPage {
        guard Self.validScratchpadSession(id), let version = Operations.ReadFileDiff.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let body: Components.Schemas.ReadFileDiffInput = try generated(input, as: Components.Schemas.ReadFileDiffInput.self)
        let output = try await api.readFileDiff(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body))
        guard case let .ok(response) = output else { throw DiffReadError(code: DiffReadError.code(in: output)) }
        let page: WireFileDiffPage = try generated(try response.body.json, as: WireFileDiffPage.self)
        try DiffValidation.observation(page.observation, session: id, target: input.targetId, revision: input.targetRevision)
        guard page.file.path == input.path, input.expectedFileRevision == nil || page.file.fileRevision == input.expectedFileRevision else { throw ClientError.invalidPayload }
        try DiffValidation.file(page.file)
        try DiffValidation.hunks(page)
        try DiffValidation.cursor(page.nextCursor)
        return page
    }

    private func annotationPath(_ id: String) throws -> String {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            throw MutationNotSent(reason: "The session identity is invalid.")
        }
        return "v1/sessions/" + id + "/annotations"
    }

    public func annotations(_ id: String) async throws -> [FileAnnotation] {
        guard Self.validScratchpadSession(id), let version = Operations.ListAnnotations.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        var result: [FileAnnotation] = []; var cursor: String?; var seen = Set<String>()
        repeat {
            let output = try await generatedOperation { try await api.listAnnotations(path: .init(sessionID: id), query: .init(cursor: cursor, pageSize: 100), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version)) }
            guard case let .ok(response) = output else { throw Self.statusFailure(output) }
            let page: WireAnnotationPage = try generated(try response.body.json, as: WireAnnotationPage.self)
            guard page.sessionId == id, let entries = page.entries, entries.count <= 100 else { throw ClientError.invalidPayload }
            for entry in entries { let value = try FileAnnotation(entry, session: id); guard value.id > (result.last?.id ?? 0), result.count < 128 else { throw ClientError.invalidPayload }; result.append(value) }
            cursor = page.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            if let cursor { guard !entries.isEmpty, seen.insert(cursor).inserted, seen.count <= 2 else { throw ClientError.invalidPayload } }
        } while cursor != nil
        return result
    }

    public func createAnnotation(_ id: String, input: WireCreateAnnotationInput) async throws -> FileAnnotation {
        guard Self.validScratchpadSession(id), FileAnnotation.validBody(input.body), let version = Operations.CreateAnnotation.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw MutationNotSent(reason: "Enter a comment of at most 16 KiB.") }
        let body: Components.Schemas.CreateAnnotationInput = try generated(input, as: Components.Schemas.CreateAnnotationInput.self)
        do {
            let output = try await api.createAnnotation(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body))
            switch output {
            case .created(let response):
                return try FileAnnotation(try generated(try response.body.json, as: WireAnnotation.self), session: id)
            case .conflict(let response):
                switch try response.body.json.error {
                case .staleFile: throw AnnotationEvidenceConflict.staleFile
                case .staleWorkspace: throw AnnotationEvidenceConflict.staleWorkspace
                case .staleTarget: throw AnnotationEvidenceConflict.staleTarget
                default: throw ClientError.http(409)
                }
            default: throw Self.statusFailure(output)
            }
        } catch let error as AnnotationEvidenceConflict { throw error }
          catch let error as ClientError { throw error }
          catch {
            // A future conflict code is intentionally preserved as an HTTP
            // fallback even when the generated closed union cannot decode it.
            if String(describing: error).contains("response: 409") { throw ClientError.http(409) }
            throw error
        }
    }

    public func updateAnnotation(_ id: String, input: WireUpdateAnnotationInput) async throws -> FileAnnotation {
        guard Self.validScratchpadSession(id), input.annotationId > 0, FileAnnotation.validBody(input.body), let version = Operations.UpdateAnnotation.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw MutationNotSent(reason: "Enter a comment of at most 16 KiB.") }
        let body: Components.Schemas.UpdateAnnotationInput = try generated(input, as: Components.Schemas.UpdateAnnotationInput.self)
        let output = try await api.updateAnnotation(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body))
        if case let .conflict(response) = output {
            switch try response.body.json.error {
            case .staleFile: throw AnnotationEvidenceConflict.staleFile
            case .staleWorkspace: throw AnnotationEvidenceConflict.staleWorkspace
            case .staleTarget: throw AnnotationEvidenceConflict.staleTarget
            default: throw ClientError.http(409)
            }
        }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let record: WireAnnotation = try generated(try response.body.json, as: WireAnnotation.self)
        guard record.id == input.annotationId else { throw ClientError.invalidPayload }; return try FileAnnotation(record, session: id)
    }

    public func deleteAnnotation(_ id: String, id annotationID: UInt64) async throws {
        guard Self.validScratchpadSession(id), annotationID > 0, annotationID <= UInt64(Int.max), let version = Operations.DeleteAnnotation.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let output = try await generatedOperation { try await api.deleteAnnotation(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(.init(annotationId: Int(annotationID)))) }
        guard case .noContent = output else { throw Self.statusFailure(output) }
    }

    public func deleteSession(_ id: String) async throws {
        guard Self.validScratchpadSession(id), let version = Operations.DeleteSession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let output = try await api.deleteSession(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version))
        guard case .noContent = output else { throw Self.statusFailure(output) }
    }

    /// Deletes a session. `cancelTasks` confirms stopping its running
    /// background tasks; without it, a session with running tasks refuses
    /// with a conflict (409).
    public func deleteSession(_ id: String, cancelTasks: Bool) async throws {
        guard Self.validScratchpadSession(id), let version = Operations.DeleteSession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let output = try await api.deleteSession(path: .init(sessionID: id), query: .init(cancelTasks: cancelTasks ? true : nil),
                                                 headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version))
        guard case .noContent = output else { throw Self.statusFailure(output) }
    }

    public func backgroundTasks(session: String, running: Bool, limit: Int) async throws -> [BackgroundTaskRecord] {
        try await backgroundTaskPage(session: session, listing: running ? .running : .all, limit: limit, cursor: nil).tasks
    }

    public func backgroundTaskPage(session: String, listing: BackgroundTaskListing, limit: Int,
                                   cursor: String?) async throws -> BackgroundTaskPage {
        guard Self.validScratchpadSession(session), (1...BackgroundTaskRecord.maxPageSize).contains(limit),
              cursor.map({ !$0.isEmpty && $0.utf8.count <= 512 }) ?? true,
              let version = Operations.QueryBackgroundTasks.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let state: String? = switch listing {
        case .all: nil
        case .running: "running"
        case .undelivered: "settled"
        }
        let query = Components.Schemas.BackgroundTaskQuery(cursor: cursor, delivered: listing == .undelivered ? false : nil,
                                                           limit: limit, sessionIds: [session], state: state)
        let output = try await generatedOperation { try await api.queryBackgroundTasks(headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(query)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let page = try response.body.json
        guard page.tasks.count <= limit, listing != .undelivered || page.tasks.allSatisfy({ $0.delivered != true }) else { throw ClientError.invalidPayload }
        let tasks = try page.tasks.map { try BackgroundTaskRecord($0, session: session) }
        let matches = switch listing {
        case .all: true
        case .running: tasks.allSatisfy(\.running)
        case .undelivered: tasks.allSatisfy { !$0.running }
        }
        guard Set(tasks.map(\.id)).count == tasks.count, matches else { throw ClientError.invalidPayload }
        let next = page.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
        guard next.map({ $0.utf8.count <= 512 }) ?? true else { throw ClientError.invalidPayload }
        return BackgroundTaskPage(tasks: tasks, nextCursor: next)
    }

    /// Reads the session's running tasks, then its undelivered ones, page by
    /// page to the last, handing each page's tasks to `take`. A failed read,
    /// or a cursor the listing gave before, ends it; a later snapshot that
    /// still lists only some tasks reads them again.
    fileprivate func readUnlistedTasks(_ id: String, take: ([BackgroundTaskRecord]) -> Void) async {
        for listing in [BackgroundTaskListing.running, .undelivered] {
            var cursor: String?
            var seen: Set<String> = []
            repeat {
                guard !Task.isCancelled,
                      let page = try? await backgroundTaskPage(session: id, listing: listing,
                                                               limit: BackgroundTaskRecord.maxPageSize, cursor: cursor),
                      !Task.isCancelled else { return }
                take(page.tasks)
                cursor = page.nextCursor
                if let next = cursor, !seen.insert(next).inserted { return }
            } while cursor != nil
        }
    }

    public func cancelBackgroundTask(session: String, id: String) async throws -> BackgroundTaskRecord {
        guard Self.validScratchpadSession(session), id.hasPrefix("task_"),
              let version = Operations.CancelBackgroundTask.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw MutationNotSent(reason: "The task identity is invalid.") }
        let output = try await generatedOperation { try await api.cancelBackgroundTask(path: .init(sessionID: session, taskID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let task = try BackgroundTaskRecord(try response.body.json, session: session)
        guard task.id == id else { throw ClientError.invalidPayload }
        return task
    }

    public func readBackgroundTaskLog(session: String, id: String, offset: Int64) async throws -> BackgroundTaskLogChunk {
        guard Self.validScratchpadSession(session), id.hasPrefix("task_"), offset >= 0, offset <= Int64(Int.max),
              let version = Operations.ReadBackgroundTaskLog.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let output = try await generatedOperation { try await api.readBackgroundTaskLog(path: .init(sessionID: session, taskID: id), query: .init(offset: Int(offset)), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let chunk = try BackgroundTaskLogChunk(try response.body.json)
        guard chunk.offset == offset || (chunk.data.isEmpty && chunk.offset == chunk.size) else { throw ClientError.invalidPayload }
        return chunk
    }

    public func disposeSession(_ id: String) async throws {
        guard Self.validScratchpadSession(id), let version = Operations.DisposeTemporarySession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let output = try await api.disposeTemporarySession(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version))
        guard case .noContent = output else { throw Self.statusFailure(output) }
    }

    public func forkSession(_ id: String, input: WireForkSessionInput) async throws -> ForkedSession {
        guard Self.validScratchpadSession(id), let version = Operations.ForkSession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw MutationNotSent(reason: "The source session identity is invalid.") }
        let body: Components.Schemas.ForkSessionInput = try generated(input, as: Components.Schemas.ForkSessionInput.self)
        let output = try await generatedOperation { try await api.forkSession(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body)) }
        guard case let .created(response) = output else { throw Self.statusFailure(output) }
        let result: WireForkSessionResult = try response.body.json
        let record = result.session
        guard record.id != id, record.parentSessionId == id, record.temporary != true,
              input.prompt != nil || result.firstTurnError == nil else { throw ClientError.invalidPayload }
        if let message = result.firstTurnError?.message {
            guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  PluginCommand.safeText(message, limit: .max) else { throw ClientError.invalidPayload }
        }
        return ForkedSession(session: try SessionProjection.summary(record), firstTurnError: result.firstTurnError?.message)
    }

    public func renameSession(_ id: String, name: String) async throws -> SessionExcerpt {
        guard Self.validScratchpadSession(id), let name = SessionName.normalized(name), let version = Operations.RenameSession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw MutationNotSent(reason: "Enter a valid session name of at most 256 bytes.") }
        let body: Components.Schemas.RenameSessionInput = try generated(WireRenameSessionInput(name: name), as: Components.Schemas.RenameSessionInput.self)
        let output = try await generatedOperation { try await api.renameSession(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let record: WireSessionInfo = try generated(try response.body.json, as: WireSessionInfo.self)
        guard record.id == id, record.name == name else { throw ClientError.invalidPayload }
        return try SessionProjection.summary(record)
    }

    private func bashPath(_ session: String, _ id: String? = nil) throws -> String {
        func valid(_ value: String) -> Bool { !value.isEmpty && value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" } }
        guard valid(session), id.map(valid) ?? true else { throw ClientError.invalidPayload }
        return "v1/sessions/" + session + "/bash-executions" + (id.map { "/" + $0 } ?? "")
    }
    public func dismissSubagent(_ session: String, conversation: String, generation: UInt64) async throws {
        guard !session.isEmpty, session.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
              conversation.hasPrefix("subagent_"), conversation.dropFirst(9).count == 32,
              conversation.dropFirst(9).allSatisfy({ "0123456789abcdef".contains($0) }), generation > 0 else {
            throw MutationNotSent(reason: "Invalid subagent conversation identity.")
        }
        let input = WireSubagentOperationInput(action: .init(rawValue: "dismiss")!, agent: nil, message: nil,
            conversationId: conversation, taskId: nil, timeoutMs: nil, generation: generation)
        let body: Components.Schemas.SubagentOperationInput = try generated(input, as: Components.Schemas.SubagentOperationInput.self)
        let output = try await api.operateSubagent(path: .init(sessionID: session), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53), body: .json(body))
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let result: WireSubagentOperationResult = try generated(try response.body.json, as: WireSubagentOperationResult.self)
        guard result.dismissed == true else { throw ClientError.invalidPayload }
    }

    public func configureSubagent(_ session: String, conversation: String, generation: UInt64,
                           model: String?, thinking: String?) async throws -> SubagentConfigurationResult {
        func rendererSafe(_ value: String, limit: Int) -> Bool {
            !value.isEmpty && value.utf8.count <= limit && !value.unicodeScalars.contains {
                $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
            }
        }
        func validExactModel(_ value: String) -> Bool {
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
                && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
                && rendererSafe(value, limit: 256)
        }
        let validModel = model.map(validExactModel) ?? true
        guard !session.isEmpty, session.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
              conversation.hasPrefix("subagent_"), conversation.dropFirst(9).count == 32,
              conversation.dropFirst(9).allSatisfy({ "0123456789abcdef".contains($0) }),
              generation > 0, generation <= UInt64(Int.max), model != nil || thinking != nil, validModel,
              thinking.map({ WireThinkingLevel(rawValue: $0) != nil }) ?? true else {
            throw MutationNotSent(reason: "Invalid subagent configuration.")
        }
        let body = Components.Schemas.ConfigureSubagentInput(generation: Int(generation), model: model, thinkingLevel: thinking)
        let output = try await generatedOperation {
            try await api.configureSubagent(path: .init(sessionID: session, conversationID: conversation),
                headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53), body: .json(body))
        }
        switch output {
        case .ok(let response):
            let result = try response.body.json
            let applied = result.conversation
            // The response must describe exactly the requested conversation and patch.
            guard applied.id == conversation, applied.generation == Int(generation),
                  model.map({ $0 == applied.model }) ?? !applied.model.isEmpty,
                  thinking.map({ $0 == applied.thinkingLevel }) ?? (WireThinkingLevel(rawValue: applied.thinkingLevel) != nil),
                  (result.compacted == true) == !(result.checkpointId ?? "").isEmpty,
                  validExactModel(applied.model),
                  (result.warnings?.count ?? 0) <= 16,
                  (result.warnings ?? []).allSatisfy({ rendererSafe($0, limit: 4096) }) else { throw ClientError.invalidPayload }
            return SubagentConfigurationResult(model: applied.model, thinkingLevel: applied.thinkingLevel,
                                               warnings: result.warnings ?? [])
        case .badRequest(let response):
            switch try response.body.json.error {
            case .invalidRequest(let error): throw SubagentConfigurationRejected(message: error.message)
            }
        case .unprocessableContent(let response):
            switch try response.body.json.error {
            case .unprocessable(let error): throw SubagentConfigurationRejected(message: error.message)
            }
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented(let status, _): throw ClientError.http(status)
        }
    }

    public func sendSubagent(_ session: String, agent: String, conversation: String?, message: String) async throws -> SubagentReceipt {
        guard !session.isEmpty, session.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
              !agent.isEmpty, agent.utf8.count <= 128, !agent.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "\\" }),
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              message.utf8.count <= 128 * 1024, !message.contains("\0") else {
            throw MutationNotSent(reason: "Invalid subagent message.")
        }
        let input = WireSubagentOperationInput(action: .init(rawValue: conversation == nil ? "start" : "message")!, agent: conversation == nil ? agent : nil,
            message: message, conversationId: conversation, taskId: nil, timeoutMs: nil, generation: nil)
        let body: Components.Schemas.SubagentOperationInput = try generated(input, as: Components.Schemas.SubagentOperationInput.self)
        let output = try await generatedOperation { try await api.operateSubagent(path: .init(sessionID: session), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53), body: .json(body)) }
        guard case let .accepted(response) = output else { throw Self.statusFailure(output) }
        let result: WireSubagentOperationResult = try generated(try response.body.json, as: WireSubagentOperationResult.self)
        return try SubagentReceipt(result, agent: agent, conversation: conversation)
    }

    public func startBash(_ session: String, input: WireBashExecutionInput) async throws -> BashExecution {
        guard input.executionId.hasPrefix("bash_"), !input.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              input.command.utf8.count <= 64 * 1024, !input.command.contains("\0") else { throw MutationNotSent(reason: "Invalid shell command.") }
        let body: Components.Schemas.BashExecutionInput = try generated(input, as: Components.Schemas.BashExecutionInput.self)
        let output = try await generatedOperation { try await api.startBash(path: .init(sessionID: session), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53), body: .json(body)) }
        guard case let .accepted(response) = output else { throw Self.statusFailure(output) }
        let wire: WireBashExecution = try generated(try response.body.json, as: WireBashExecution.self)
        guard wire.id == input.executionId, wire.command == input.command,
              (wire.excludeFromContext == true) == (input.excludeFromContext == true) else { throw ClientError.invalidPayload }
        return try BashExecution(wire, session: session)
    }
    public func bash(_ session: String, id: String) async throws -> BashExecution {
        let output = try await generatedOperation { try await api.getBash(path: .init(sessionID: session, executionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let wire: WireBashExecution = try generated(try response.body.json, as: WireBashExecution.self)
        guard wire.id == id else { throw ClientError.invalidPayload }
        return try BashExecution(wire, session: session)
    }
    public func abortBash(_ session: String, id: String) async throws {
        let output = try await generatedOperation { try await api.abortBash(path: .init(sessionID: session, executionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .accepted(response) = output else { throw Self.statusFailure(output) }
        let reply: [String: Bool] = try generated(try response.body.json, as: [String: Bool].self)
        guard reply["aborting"] == true else { throw ClientError.invalidPayload }
    }

    /// Blocks on the server-pushed repository-status stream: latest snapshot
    /// first, then deduplicated latest-only `vcs.status` records, with comment
    /// heartbeats. Reconnection is the caller's policy; every record is
    /// strictly decoded and re-validated at this boundary before delivery.
    public func watchVCS(_ id: String, receive: @escaping @Sendable (WireSessionVCSStatus) async -> Void) async throws {
        guard Self.validScratchpadSession(id) else { throw ClientError.invalidPayload }
        guard let protocolVersion = Operations.StreamSessionVCS.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output: Operations.StreamSessionVCS.Output
        do {
            output = try await api.streamSessionVCS(
                path: .init(sessionID: id),
                headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion)
            )
        } catch let error as OpenAPIRuntime.ClientError {
            // Preserve the transport's classifications, such as a stream
            // response with the wrong content type.
            if let failure = error.underlyingError as? ClientError { throw failure }
            // A response the contract cannot decode, such as an undeclared
            // code or a body that is not the error envelope, is a protocol
            // violation. Failures before any response remain transient.
            if error.response != nil { throw ClientError.invalidPayload }
            throw error
        }
        let body: HTTPBody
        switch output {
        case .ok(let response): body = try response.body.textEventStream
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented: throw ClientError.invalidPayload // Not a declared pre-stream failure.
        }
        for try await event in body.asDecodedServerSentEvents() {
            try Task.checkCancellation()
            if let status = try VCSStatusRecords.decode(event, session: id) { await receive(status) }
        }
        try Task.checkCancellation()
        // A truncated record is not an update; the stream simply ended.
        throw ClientError.disconnected
    }

    /// Blocks on the server-pushed pull request stream: the current status
    /// first, then deduplicated latest-only `pullRequest.status` records,
    /// with comment heartbeats. Reconnection is the caller's policy. Every
    /// record is strictly decoded and validated at this boundary. A server
    /// that predates the stream fails with `PullRequestStreamNotServed`.
    public func watchPullRequest(_ id: String, receive: @escaping @Sendable (SessionPullRequestUpdate) async -> Void) async throws {
        guard Self.validScratchpadSession(id) else { throw ClientError.invalidPayload }
        guard let protocolVersion = Operations.StreamSessionPullRequest.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output: Operations.StreamSessionPullRequest.Output
        do {
            output = try await api.streamSessionPullRequest(
                path: .init(sessionID: id),
                headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion)
            )
        } catch let error as OpenAPIRuntime.ClientError {
            if let failure = error.underlyingError as? ClientError { throw failure }
            // A declared not_found decodes; an older server's unrouted 404 doesn't.
            if error.response?.status.code == 404 { throw PullRequestStreamNotServed() }
            if error.response != nil { throw ClientError.invalidPayload }
            throw error
        }
        let body: HTTPBody
        switch output {
        case .ok(let response): body = try response.body.textEventStream
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented: throw ClientError.invalidPayload
        }
        for try await event in body.asDecodedServerSentEvents() {
            try Task.checkCancellation()
            if let status = try PullRequestStatusRecords.decode(event, session: id) { await receive(status) }
        }
        try Task.checkCancellation()
        throw ClientError.disconnected
    }

    public func watchPluginNotifications(_ id: String, receive: @escaping @Sendable (PluginNotification) async -> Void) async throws {
        guard Self.validScratchpadSession(id) else { throw ClientError.invalidPayload }
        guard let protocolVersion = Operations.StreamPluginToasts.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output: Operations.StreamPluginToasts.Output
        do {
            output = try await api.streamPluginToasts(
                path: .init(sessionID: id),
                headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion)
            )
        } catch let error as OpenAPIRuntime.ClientError {
            if let failure = error.underlyingError as? ClientError { throw failure }
            if error.response != nil { throw ClientError.invalidPayload }
            throw error
        }
        let body: HTTPBody
        switch output {
        case .ok(let response): body = try response.body.textEventStream
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented: throw ClientError.invalidPayload
        }
        for try await event in body.asDecodedServerSentEvents() {
            try Task.checkCancellation()
            if let notification = try PluginToastRecords.decode(event) { await receive(notification) }
        }
        try Task.checkCancellation()
        throw ClientError.disconnected
    }

    /// Watches the session catalog for changes over one connection.
    public func watchSessionCatalog(receive: @escaping @Sendable (SessionCatalogEvent) async -> Void) async throws {
        try Task.checkCancellation()
        guard let protocolVersion = Operations.StreamSessionCatalogEvents.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output: Operations.StreamSessionCatalogEvents.Output
        do {
            output = try await api.streamSessionCatalogEvents(headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion))
        } catch let error as OpenAPIRuntime.ClientError {
            if let failure = error.underlyingError as? ClientError { throw failure }
            // An older server's unrouted 404 has no declared error envelope.
            if error.response?.status.code == 404 { throw SessionCatalogNotServed() }
            if error.response != nil { throw ClientError.invalidPayload }
            throw error
        }
        let body: HTTPBody
        switch output {
        case .ok(let response): body = try response.body.textEventStream
        case .notFound: throw SessionCatalogNotServed()
        case .undocumented: throw ClientError.invalidPayload
        default: throw Self.statusFailure(output)
        }
        var initialized = false
        for try await event in body.asDecodedServerSentEvents() {
            try Task.checkCancellation()
            guard let change = try SessionCatalogEvent.decode(event) else { continue }
            if !initialized {
                guard case .changed = change else { throw ClientError.invalidPayload }
                initialized = true
            }
            await receive(change)
        }
        try Task.checkCancellation()
        throw ClientError.disconnected
    }

    /// Runs one connection to the server's deletion notices (ADR 0089): it
    /// opens the stream, by which time the server has subscribed, asks which
    /// of `known` were deleted, then reports each live deletion. A server that
    /// predates the notices fails with `SessionDeletionsNotServed`.
    public func watchSessionDeletions(known: @escaping @Sendable () async -> [String],
                                      deleted: @escaping @Sendable ([String]) async -> Void) async throws {
        let output: Operations.StreamServerEvents.Output
        do {
            output = try await api.streamServerEvents(headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53))
        } catch let error as OpenAPIRuntime.ClientError {
            if let failure = error.underlyingError as? ClientError { throw failure }
            // An older server's unrouted 404 has no error body.
            if error.response?.status.code == 404 { throw SessionDeletionsNotServed() }
            if error.response != nil { throw ClientError.invalidPayload }
            throw error
        }
        let body: HTTPBody
        switch output {
        case .ok(let response): body = try response.body.textEventStream
        case .notFound: throw SessionDeletionsNotServed()
        default: throw Self.statusFailure(output)
        }
        for batch in SessionDeletionRecords.batches(await known()) {
            try Task.checkCancellation()
            let proven = try await lookupSessionDeletions(batch)
            if !proven.isEmpty { await deleted(proven) }
        }
        for try await event in body.asDecodedServerSentEvents() {
            try Task.checkCancellation()
            if let id = try SessionDeletionRecords.decode(event) { await deleted([id]) }
        }
        try Task.checkCancellation()
        throw ClientError.disconnected
    }

    /// Which of `ids`, at most 256 valid session IDs, the server proves
    /// deleted. An answer that names any session it wasn't asked about is
    /// rejected.
    public func lookupSessionDeletions(_ ids: [String]) async throws -> [String] {
        guard !ids.isEmpty, ids.count <= SessionDeletionRecords.lookupLimit,
              ids.allSatisfy(SessionDeletionRecords.validSessionID) else { throw ClientError.invalidPayload }
        let output: Operations.LookupSessionDeletions.Output
        do {
            output = try await api.lookupSessionDeletions(headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53),
                                                          body: .json(.init(sessionIds: ids)))
        } catch let error as OpenAPIRuntime.ClientError {
            if let failure = error.underlyingError as? ClientError { throw failure }
            if error.response?.status.code == 404 { throw SessionDeletionsNotServed() }
            if let status = error.response?.status.code, !(200..<300).contains(status) { throw ClientError.http(status) }
            if error.response != nil { throw ClientError.invalidPayload }
            throw error
        }
        switch output {
        case .ok(let response): return try SessionDeletionRecords.validated(try response.body.json.deleted, asked: ids)
        case .notFound: throw SessionDeletionsNotServed()
        default: throw Self.statusFailure(output)
        }
    }

    public func executePluginCommand(_ id: String, input: WirePluginCommandInput) async throws {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              PluginCommand.validSelection(id: input.id, instance: input.instance), input.args.utf8.count <= 64 * 1024,
              !input.args.contains("\0") else { throw MutationNotSent(reason: "Invalid plugin command or arguments.") }
        guard let protocolVersion = Operations.ExecutePluginCommand.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output: Operations.ExecutePluginCommand.Output
        do {
            output = try await api.executePluginCommand(
                path: .init(sessionID: id),
                headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion),
                body: .json(.init(args: input.args, id: input.id, instance: input.instance))
            )
        } catch let error as OpenAPIRuntime.ClientError {
            if let failure = error.underlyingError as? ClientError { throw failure }
            if error.response != nil { throw ClientError.invalidPayload }
            throw error
        }
        switch output {
        case .noContent: return
        case .conflict(let response):
            switch try response.body.json.error {
            case .pluginCommandUnavailable: throw PluginCommandFailure(unavailable: true)
            case .conflict, .instanceMismatch: throw ClientError.http(409)
            }
        case .unprocessableContent: throw PluginCommandFailure(unavailable: false)
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented: throw ClientError.invalidPayload
        }
    }

    public func submitPromptCommand(_ id: String, input: WirePromptCommandInput) async throws -> WirePromptSubmission {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              PromptCommand.validName(input.name), (input.args?.utf8.count ?? 0) <= 128 * 1024,
              !(input.args ?? "").contains("\0") else { throw MutationNotSent(reason: "Invalid prompt command or arguments.") }
        guard let version = Operations.SubmitPromptCommand.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.incompatible }
        let body: Components.Schemas.PromptCommandInput = try generated(input, as: Components.Schemas.PromptCommandInput.self)
        let output = try await generatedOperation { try await api.submitPromptCommand(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body)) }
        guard case let .accepted(response) = output else { throw Self.statusFailure(output) }
        let result: WirePromptSubmission = try generated(try response.body.json, as: WirePromptSubmission.self)
        _ = try FollowUpState(result.queue)
        guard result.queued ? (result.steered != true && result.reservation == nil && result.queue.count > 0) : result.reservation?.sessionId == id,
              result.queued || !(result.reservation?.turnId ?? "").isEmpty else { throw ClientError.invalidPayload }
        rememberPlainTurn(result)
        return result
    }

    public func compactSession(_ id: String, input: WireCompactSessionInput) async throws -> WireCompactSessionResult {
        guard Self.validScratchpadSession(id), !input.operationId.isEmpty, input.operationId.utf8.count <= 256, let version = Operations.CompactSession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let body: Components.Schemas.CompactSessionInput = try generated(input, as: Components.Schemas.CompactSessionInput.self)
        let output = try await generatedOperation { try await api.compactSession(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body)) }
        if case let .unprocessableContent(response) = output {
            switch try response.body.json.error { case .compactionFailed(let error): throw CompactionFailed(error.details) }
        }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let result: WireCompactSessionResult = try generated(try response.body.json, as: WireCompactSessionResult.self)
        guard result.operationId == input.operationId, result.eventStreamId.hasPrefix("stream_"), !result.compacted || !(result.checkpointId ?? "").isEmpty else { throw ClientError.invalidPayload }
        return result
    }

    public func reloadSession(_ id: String) async throws -> WireReloadSessionResult {
        guard Self.validScratchpadSession(id), let version = Operations.ReloadSession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let output = try await generatedOperation { try await api.reloadSession(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let result: WireReloadSessionResult = try generated(try response.body.json, as: WireReloadSessionResult.self)
        guard result.sessionId == id, !result.eventStreamId.isEmpty, (1...512).contains(result.sources?.count ?? 0), (result.diagnostics?.count ?? 0) <= 256, (result.warnings?.count ?? 0) <= 8, (result.sources ?? []).allSatisfy({ !$0.id.isEmpty && !$0.sectionId.isEmpty }), (result.diagnostics ?? []).allSatisfy({ ["info", "warning"].contains($0.severity) && !$0.code.isEmpty && !$0.message.isEmpty }) else { throw ClientError.invalidPayload }
        return result
    }

    public func changeDirectory(_ id: String, input: WireChangeCWDInput) async throws -> SessionExcerpt {
        guard Self.validScratchpadSession(id), !input.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let version = Operations.ChangeSessionCWD.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let body: Components.Schemas.ChangeCWDInput = try generated(input, as: Components.Schemas.ChangeCWDInput.self)
        let output = try await api.changeSessionCWD(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body))
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let result: WireChangeWorkspaceCWDResult = try generated(try response.body.json, as: WireChangeWorkspaceCWDResult.self)
        guard result.session.id == id, result.workspace.sessionId == id, result.workspace.cwd == result.session.cwd else { throw ClientError.invalidPayload }
        return try SessionProjection.summary(result.session)
    }

    /// The session's workspace, when it is ready.
    public func workspace(_ id: String) async throws -> WireWorkspaceRef {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { throw ClientError.invalidPayload }
        let output = try await api.getWorkspace(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53))
        guard case let .ok(response) = output else { throw WorkspaceFileError.unavailable }
        let workspace: WireWorkspaceRef = try generated(try response.body.json, as: WireWorkspaceRef.self)
        guard workspace.sessionId == id, workspace.state == "ready" else { throw WorkspaceFileError.unavailable }
        return workspace
    }

    public func vcs(_ id: String) async throws -> WireSessionVCSStatus {
        guard Self.validScratchpadSession(id) else { throw ClientError.invalidPayload }
        guard let protocolVersion = Operations.GetSessionVCS.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output = try await api.getSessionVCS(
            path: .init(sessionID: id),
            headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion)
        )
        let payload: Components.Schemas.SessionVCSStatus
        switch output {
        case .ok(let response): payload = try response.body.json
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented(let status, _): throw ClientError.http(status)
        }
        guard payload.sessionId == id, payload.cwd.hasPrefix("/") else { throw ClientError.invalidPayload }
        return PullRequestLink.sanitized(WireSessionVCSStatus(payload))
    }

    public func models() async throws -> [WireModelCapability] {
        let output = try await generatedOperation { try await api.listModels(headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let catalog: WireModelCatalog = try generated(try response.body.json, as: WireModelCatalog.self)
        return try validatedModels(catalog)
    }

    public func refreshModels() async throws -> [WireModelCapability] {
        let output = try await generatedOperation { try await api.refreshModels(headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let catalog: WireModelCatalog = try generated(try response.body.json, as: WireModelCatalog.self)
        return try validatedModels(catalog)
    }

    private func validatedModels(_ catalog: WireModelCatalog) throws -> [WireModelCapability] {
        let models = catalog.models ?? []
        guard Set(models.map(\.id)).count == models.count,
              models.allSatisfy({ $0.id.contains("/") && !$0.name.isEmpty && !($0.thinkingLevels ?? []).isEmpty }) else { throw ClientError.invalidPayload }
        return models.filter(\.available)
    }

    public func configure(_ id: String, input: WireConfigureSessionInput) async throws -> WireConfigureSessionResult {
        guard Self.validScratchpadSession(id), let version = Operations.ConfigureSession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let body: Components.Schemas.ConfigureSessionInput = try generated(input, as: Components.Schemas.ConfigureSessionInput.self)
        let output = try await generatedOperation { try await api.configureSession(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body)) }
        // A model change that needs compaction fails when the compaction does.
        if case let .unprocessableContent(response) = output {
            switch try response.body.json.error { case .compactionFailed(let error): throw CompactionFailed(error.details) }
        }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let result: WireConfigureSessionResult = try generated(try response.body.json, as: WireConfigureSessionResult.self)
        guard result.session.id == id, result.session.model == input.model, result.session.configurationRevision > input.expectedRevision, !result.eventStreamId.isEmpty else { throw ClientError.invalidPayload }
        _ = try SessionProjection.summary(result.session)
        return result
    }

    public func files(_ id: String) async throws -> [String] { try await files(id, refresh: false) }

    public func files(_ id: String, refresh: Bool) async throws -> [String] {
        try await fileIndex(id, refresh: refresh).paths
    }

    public func fileIndex(_ id: String, refresh: Bool) async throws -> FileIndex {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { throw ClientError.invalidPayload }
        let output = try await generatedOperation { try await api.getSessionFileIndex(path: .init(sessionID: id), query: .init(refresh: refresh ? true : nil), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let index: WireSessionFileIndex = try generated(try response.body.json, as: WireSessionFileIndex.self)
        guard index.sessionId == id, index.cwd.hasPrefix("/"), let entries = index.entries,
              entries.count <= 4000 else { throw ClientError.invalidPayload }
        for entry in entries {
            let path = entry.path
            guard !path.isEmpty, path.utf8.count <= 4096, !path.hasPrefix("/"),
                  !path.contains("\\"), !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  !path.contains("//"), path.hasSuffix("/") == (entry.isDir == true) else { throw ClientError.invalidPayload }
        }
        var seen = Set<String>()
        return FileIndex(paths: entries.map(\.path).filter { seen.insert($0).inserted }, cwd: index.cwd, truncated: index.truncated)
    }

    // Attachment bytes retain the narrow raw path: generated multipart encoding
    // labels the binary part as text/plain, while reads do not expose the
    // integrity headers this client validates before displaying content.
    private func sendAttachmentUpload(_ request: URLRequest) async throws -> WireAttachmentInfo {
        let (bytes, response) = try await TransportFailures.bytes(session, request, reporting: failures)
        defer { bytes.task.cancel() }
        return try await withTaskCancellationHandler {
            guard let response = response as? HTTPURLResponse else { throw ClientError.invalidPayload }
            guard response.statusCode == 201 else { throw ClientError.http(response.statusCode) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 64 * 1024 else { throw ClientError.invalidPayload }
                data.append(byte)
            }
            return try JSONDecoder().decode(WireAttachmentInfo.self, from: data)
        } onCancel: { bytes.task.cancel() }
    }

    public func upload(_ id: String, filename: String, data: Data) async throws -> WireAttachmentInfo {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { throw ClientError.invalidPayload }
        guard !data.isEmpty, data.count <= 10 * 1024 * 1024 else { throw ClientError.oversized }
        let boundary = "Kit-" + UUID().uuidString
        let safeName = filename.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\"", with: "_").replacingOccurrences(of: "\\", with: "_")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = try request("v1/sessions/" + id + "/attachments")
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let info = try await sendAttachmentUpload(request)
        guard info.sessionId == id, info.id.hasPrefix("attachment_"), info.size == data.count,
              !info.filename.isEmpty, info.sha256.count == 64 else { throw ClientError.invalidPayload }
        return info
    }

    public func uploadVideo(_ id: String, file: URL) async throws -> WireAttachmentInfo {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              file.isFileURL, VideoPlaybackFile.namesVideo(file.path) else { throw ClientError.invalidPayload }
        let boundary = "Kit-" + UUID().uuidString
        let safeName = file.lastPathComponent.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\"", with: "_").replacingOccurrences(of: "\\", with: "_")
        let directory = try VideoTemporaryDirectory.make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = directory.appendingPathComponent("upload")
        let copy = Task.detached {
            let access = file.startAccessingSecurityScopedResource()
            defer { if access { file.stopAccessingSecurityScopedResource() } }
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0,
                  Int64(size) <= VideoPlaybackFile.maxBytes else { throw VideoPlaybackFile.Failure.tooLarge }
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            guard FileManager.default.createFile(atPath: body.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw ClientError.invalidPayload
            }
            let output = try FileHandle(forWritingTo: body)
            defer { try? output.close() }
            try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\nContent-Type: video/mp4\r\n\r\n".utf8))
            var count: Int64 = 0
            while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                count += Int64(chunk.count)
                guard count <= VideoPlaybackFile.maxBytes else { throw VideoPlaybackFile.Failure.tooLarge }
                try output.write(contentsOf: chunk)
            }
            guard count == size else { throw ClientError.invalidPayload }
            try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
            return count
        }
        let size = try await withTaskCancellationHandler { try await copy.value } onCancel: { copy.cancel() }
        try Task.checkCancellation()
        var request = try request("v1/sessions/" + id + "/videos")
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        let (data, response) = try await TransportFailures.upload(session, request, file: body, reporting: failures)
        guard let http = response as? HTTPURLResponse else { throw ClientError.invalidPayload }
        if http.statusCode == 404,
           (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] == nil {
            throw MutationNotSent(reason: "Update the server to attach videos.")
        }
        guard http.statusCode == 201 else { throw ClientError.http(http.statusCode) }
        guard data.count <= 64 * 1024 else { throw ClientError.oversized }
        let info = try JSONDecoder().decode(WireAttachmentInfo.self, from: data)
        guard info.sessionId == id, info.id.hasPrefix("attachment_"), info.size == size, info.mediaType == "video/mp4",
              !info.filename.isEmpty, info.sha256.count == 64 else { throw ClientError.invalidPayload }
        return info
    }

    public func resolveAttachments(_ id: String, ids: [String]) async throws -> WireAttachmentResolution {
        let input = WireAttachmentResolutionInput(attachmentIds: ids)
        let body: Components.Schemas.AttachmentResolutionInput = try generated(input, as: Components.Schemas.AttachmentResolutionInput.self)
        let output = try await api.resolveAttachments(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53), body: .json(body))
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let result: WireAttachmentResolution = try generated(try response.body.json, as: WireAttachmentResolution.self)
        let found = result.attachments ?? []
        let returned = found.map(\.id) + (result.missingAttachmentIds ?? [])
        guard Set(returned) == Set(ids), returned.count == Set(returned).count,
              found.allSatisfy({ $0.sessionId == id && $0.size > 0 && $0.size <= 16 * 1024 * 1024 }) else { throw ClientError.invalidPayload }
        return result
    }

    public func attachmentContent(_ id: String, info: WireAttachmentInfo) async throws -> Data {
        guard info.sessionId == id, info.size > 0, info.size <= 16 * 1024 * 1024,
              info.id.hasPrefix("attachment_"), info.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw ClientError.invalidPayload }
        let (bytes, response) = try await TransportFailures.bytes(session, request("v1/sessions/" + id + "/attachments/" + info.id),
                                                                  reporting: failures)
        defer { bytes.task.cancel() }
        return try await withTaskCancellationHandler {
            try check(response)
            guard let http = response as? HTTPURLResponse,
                  http.value(forHTTPHeaderField: "X-Kit-Attachment-ID") == info.id,
                  http.value(forHTTPHeaderField: "X-Kit-Session-ID") == id,
                  http.mimeType == info.mediaType else { throw ClientError.invalidPayload }
            var data = Data()
            for try await byte in bytes {
                guard data.count < info.size else { throw ClientError.oversized }
                data.append(byte)
            }
            guard data.count == info.size,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == info.sha256 else { throw ClientError.invalidPayload }
            return data
        } onCancel: { bytes.task.cancel() }
    }

    public func videoContent(_ id: String, attachmentID: String, to destination: URL) async throws {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              attachmentID.hasPrefix("attachment_"), attachmentID.utf8.count == 43,
              attachmentID.dropFirst(11).allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw ClientError.invalidPayload }
        let (bytes, response) = try await TransportFailures.bytes(session, request("v1/sessions/" + id + "/videos/" + attachmentID),
                                                                  reporting: failures)
        defer { bytes.task.cancel() }
        try await withTaskCancellationHandler {
            try check(response)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.value(forHTTPHeaderField: "X-Kit-Attachment-ID") == attachmentID,
                  http.value(forHTTPHeaderField: "X-Kit-Session-ID") == id, http.mimeType == "video/mp4",
                  let size = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                  size > 0, size <= VideoPlaybackFile.maxBytes,
                  let etag = http.value(forHTTPHeaderField: "ETag"), etag.count == 73,
                  etag.hasPrefix("\"sha256:"), etag.hasSuffix("\"") else { throw ClientError.invalidPayload }
            guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  let handle = try? FileHandle(forWritingTo: destination) else { throw ClientError.invalidPayload }
            defer { try? handle.close() }
            var complete = false
            defer { if !complete { try? FileManager.default.removeItem(at: destination) } }
            var count: Int64 = 0
            var digest = SHA256()
            var buffer = Data(capacity: 64 * 1024)
            func flush() throws {
                guard !buffer.isEmpty else { return }
                try handle.write(contentsOf: buffer)
                digest.update(data: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            for try await byte in bytes {
                guard count < size else { throw ClientError.oversized }
                count += 1
                buffer.append(byte)
                if buffer.count == 64 * 1024 { try flush() }
            }
            try flush()
            try Task.checkCancellation()
            let hex = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard count == size, etag == "\"sha256:" + hex + "\"" else { throw ClientError.invalidPayload }
            complete = true
        } onCancel: { bytes.task.cancel() }
    }

    public func downloadFile(_ id: String, target: FileDownloadTarget, cachedRevision: String?, maxBytes: Int64?,
                             to destination: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> FileDownloadResult {
        let target = target.normalized
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }), target.isValid,
              cachedRevision.map(Self.validRevision) ?? true, (maxBytes ?? 1) > 0 else { throw FileDownloadError.invalidTarget }
        var request = try request("v1/sessions/" + id + "/files/content", query: target.query)
        // The download store owns caching; URLSession's cache would answer a
        // 304 with its own copy, and keep file content in its memory.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let cachedRevision { request.setValue("\"" + cachedRevision + "\"", forHTTPHeaderField: "If-None-Match") }
        if let maxBytes { request.setValue("bytes=0-" + String(maxBytes - 1), forHTTPHeaderField: "Range") }
        let (bytes, response) = try await TransportFailures.bytes(session, request, reporting: failures)
        defer { bytes.task.cancel() }
        return try await withTaskCancellationHandler {
            guard let http = response as? HTTPURLResponse else { throw ClientError.invalidPayload }
            switch http.statusCode {
            case 200, 206, 304: break
            case 404:
                // A declared not_found decodes; an older server's unrouted 404 doesn't.
                var body = Data()
                for try await byte in bytes {
                    body.append(byte)
                    if body.count == 64 * 1024 { break }
                }
                guard let decoded = try? JSONSerialization.jsonObject(with: body) as? [String: Any], decoded["error"] is [String: Any] else {
                    throw FileDownloadError.serverNeedsUpdate
                }
                throw FileDownloadError.response(404)
            default: throw FileDownloadError.response(http.statusCode)
            }
            let info = try Self.downloadInfo(http, session: id, target: target)
            if http.statusCode == 304 {
                guard let cachedRevision, info.revision == cachedRevision else { throw ClientError.invalidPayload }
                return FileDownloadResult(info: info, notModified: true, bytes: 0, truncated: false)
            }
            // The whole file, a range from its start, or, for a file without a
            // length, its content until the limit.
            var size = info.size
            var expected: Int64? = info.size
            if http.statusCode == 206 {
                guard maxBytes != nil, let range = Self.contentRange(http), range.start == 0,
                      range.length == http.expectedContentLength else { throw ClientError.invalidPayload }
                size = range.size; expected = range.length
            }
            let file = FileDownloadInfo(session: info.session, workspace: info.workspace, path: info.path,
                                        revision: info.revision, size: size, modifiedAt: info.modifiedAt)
            guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  let handle = try? FileHandle(forWritingTo: destination) else { throw ClientError.invalidPayload }
            defer { try? handle.close() }
            var written: Int64 = 0
            var truncated = false
            var buffer = Data(capacity: 64 * 1024)
            func flush() throws {
                guard !buffer.isEmpty else { return }
                try handle.write(contentsOf: buffer)
                written += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                progress?(written, size)
            }
            for try await byte in bytes {
                if let maxBytes, written + Int64(buffer.count) >= maxBytes { truncated = true; break }
                buffer.append(byte)
                if buffer.count == 64 * 1024 { try flush() }
            }
            try flush()
            try Task.checkCancellation()
            if let expected, !truncated {
                guard written == expected else { throw ClientError.invalidPayload }
                truncated = http.statusCode == 206 && expected < (size ?? expected)
            }
            return FileDownloadResult(info: file, notModified: false, bytes: written, truncated: truncated)
        } onCancel: { bytes.task.cancel() }
    }

    public func checkFile(_ id: String, target: FileDownloadTarget) async throws -> FileDownloadInfo {
        let target = target.normalized
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }), target.isValid else {
            throw FileDownloadError.invalidTarget
        }
        var request = try request("v1/sessions/" + id + "/files/content", query: target.query)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (bytes, response) = try await TransportFailures.bytes(session, request, reporting: failures)
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { throw ClientError.invalidPayload }
        // A HEAD answer has no body to tell an older server's 404 from a
        // declared one; callers check only files they have downloaded.
        guard http.statusCode == 200 else { throw FileDownloadError.response(http.statusCode) }
        return try Self.downloadInfo(http, session: id, target: target)
    }

    /// A file revision: a workspace `file_` or a host `hostfile_` token.
    static func validRevision(_ value: String) -> Bool {
        FileDownloadInfo.validToken(value, prefix: "file_") || FileDownloadInfo.validToken(value, prefix: "hostfile_")
    }

    /// Reads and checks a download's identity headers against its request.
    static func downloadInfo(_ http: HTTPURLResponse, session: String, target: FileDownloadTarget) throws -> FileDownloadInfo {
        func header(_ name: String) -> String? { http.value(forHTTPHeaderField: name) }
        guard header("X-Kit-Session-ID") == session, let encoded = header("X-Kit-File-Path"),
              let path = encoded.removingPercentEncoding, let modifiedAt = header("X-Kit-File-Modified-At"), !modifiedAt.isEmpty else {
            throw ClientError.invalidPayload
        }
        var revision: String?
        if let etag = header("ETag") {
            guard etag.count > 2, etag.hasPrefix("\""), etag.hasSuffix("\""), validRevision(String(etag.dropFirst().dropLast())) else {
                throw ClientError.invalidPayload
            }
            revision = String(etag.dropFirst().dropLast())
        }
        let workspace = header("X-Kit-Workspace-ID")
        switch target {
        case .workspace(let id, let requested):
            guard workspace == id, path == requested, revision.map({ $0.hasPrefix("file_") }) ?? true else { throw ClientError.invalidPayload }
        case .host(let requested):
            guard workspace == nil, FilePaths.hostPath(path, answers: requested),
                  revision.map({ $0.hasPrefix("hostfile_") }) ?? true else { throw ClientError.invalidPayload }
        }
        // A file without a revision has no length; one with a revision has one.
        let length = http.expectedContentLength
        let size: Int64? = revision == nil ? nil : (http.statusCode == 200 && length > 0 ? length : nil)
        if revision != nil, http.statusCode == 200, size == nil { throw ClientError.invalidPayload }
        return FileDownloadInfo(session: session, workspace: workspace, path: path, revision: revision, size: size, modifiedAt: modifiedAt)
    }

    /// Reads `bytes start-end/size` from a 206 response.
    static func contentRange(_ http: HTTPURLResponse) -> (start: Int64, length: Int64, size: Int64)? {
        guard let value = http.value(forHTTPHeaderField: "Content-Range"), value.hasPrefix("bytes ") else { return nil }
        let parts = value.dropFirst(6).split(separator: "/")
        guard parts.count == 2, let size = Int64(parts[1]) else { return nil }
        let span = parts[0].split(separator: "-")
        guard span.count == 2, let start = Int64(span[0]), let end = Int64(span[1]), start >= 0, end >= start, end < size else { return nil }
        return (start, end - start + 1, size)
    }

    public func respond(_ id: String, input: WireInteractionResponse) async throws {
        guard input.requestId.hasPrefix("interaction_"), input.requestId.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw ClientError.invalidPayload }
        let body: Components.Schemas.InteractionResponse = try generated(input, as: Components.Schemas.InteractionResponse.self)
        let output = try await generatedOperation { try await api.respondInteraction(path: .init(sessionID: id, interactionID: input.requestId), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53), body: .json(body)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        guard try response.body.json.settled else { throw ClientError.invalidPayload }
    }

    public func createSession(_ input: WireCreateSessionInput) async throws -> SessionExcerpt {
        guard let version = Operations.CreateSession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.incompatible }
        let body: Components.Schemas.CreateSessionInput = try generated(input, as: Components.Schemas.CreateSessionInput.self)
        let output = try await generatedOperation { try await api.createSession(headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version), body: .json(body)) }
        let response: Operations.CreateSession.Output.Created
        switch output {
        case .created(let created): response = created
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .conflict: throw ClientError.http(409)
        case .contentTooLarge: throw ClientError.http(413)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented(let status, _): throw ClientError.http(status)
        }
        let record: WireSessionInfo = try generated(try response.body.json, as: WireSessionInfo.self)
        guard input.id == nil || input.id == record.id else { throw ClientError.invalidPayload }
        return try SessionProjection.summary(record)
    }


    public func submit(_ id: String, input: WirePromptInput) async throws -> WirePromptSubmission {
        let body: Components.Schemas.PromptInput = try generated(input, as: Components.Schemas.PromptInput.self)
        let output = try await generatedOperation { try await api.submitPrompt(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53), body: .json(body)) }
        guard case let .accepted(response) = output else { throw Self.statusFailure(output) }
        let result: WirePromptSubmission = try generated(try response.body.json, as: WirePromptSubmission.self)
        _ = try FollowUpState(result.queue)
        guard result.queued ? (result.reservation == nil && result.queue.count > 0) : result.reservation?.sessionId == id,
              result.queued || !(result.reservation?.turnId ?? "").isEmpty else { throw ClientError.invalidPayload }
        if (input.attachmentIds ?? []).isEmpty { rememberPlainTurn(result) }
        return result
    }

    /// Remembers a turn this client started that has no attachments.
    private func rememberPlainTurn(_ result: WirePromptSubmission) {
        guard !result.queued, result.steered != true, let turn = result.reservation?.turnId, !turn.isEmpty else { return }
        plainTurns.withLock { turns in
            turns.append(turn)
            if turns.count > Self.plainTurnLimit { turns.removeFirst(turns.count - Self.plainTurnLimit) }
        }
    }

    public func restoreFollowUps(_ id: String) async throws -> WireRestoreFollowUpsResult {
        let output = try await generatedOperation { try await api.restoreTurnFollowUps(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let result: WireRestoreFollowUpsResult = try generated(try response.body.json, as: WireRestoreFollowUpsResult.self)
        _ = try FollowUpState(result.queue)
        guard result.queue.count == 0, (result.messages?.count ?? 0) <= 64,
              (result.messages ?? []).allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !($0.attachmentIds ?? []).isEmpty }) else { throw ClientError.invalidPayload }
        return result
    }
    public func promoteFollowUps(_ id: String) async throws -> WirePromoteFollowUpsResult {
        let output = try await generatedOperation { try await api.promoteTurnFollowUps(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let result: WirePromoteFollowUpsResult = try generated(try response.body.json, as: WirePromoteFollowUpsResult.self)
        _ = try FollowUpState(result.queue)
        guard result.promoted >= 0, result.promoted <= 64, result.queue.count == 0 else { throw ClientError.invalidPayload }
        return result
    }
    public func abort(_ id: String, turn: String) async throws {
        guard !turn.isEmpty, turn.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { throw MutationNotSent(reason: "The turn identity is invalid.") }
        let output = try await generatedOperation { try await api.abortTurn(path: .init(sessionID: id, turnID: turn), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .accepted(response) = output else { throw Self.statusFailure(output) }
        guard try response.body.json.aborting else { throw ClientError.invalidPayload }
    }

    public func sessions() async throws -> [SessionExcerpt] {
        guard let version = Operations.ListSessions.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.incompatible }
        let output = try await api.listSessions(query: .init(), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version))
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let list: [WireSessionInfo] = try generated(try response.body.json.sessions, as: [WireSessionInfo].self)
        return try list.map { try SessionProjection.summary($0) }
    }

    public func sessionsByAttention() async throws -> AttentionListing {
        guard let version = Operations.ListSessions.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.incompatible }
        let output = try await api.listSessions(query: .init(order: .attention), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version))
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let body = try response.body.json
        guard body.order == .attention else {
            guard body.sessions.allSatisfy({ $0.activity == nil }) else { throw ClientError.invalidPayload }
            return .unordered(try body.sessions.map { try SessionProjection.summary($0) })
        }
        return .ordered(try Self.listed(body.sessions))
    }

    /// Projects a list in the attention order. Each session's activity must be
    /// well formed, and the sessions must come in the order's groups: waiting,
    /// then running, then idle. Within a group the server's order stands;
    /// dates read here keep less precision than it compared.
    static func listed(_ sessions: [Components.Schemas.SessionInfo]) throws -> [ListedSession] {
        var seen = Set<String>()
        var listed: [ListedSession] = []
        for info in sessions {
            guard seen.insert(info.id).inserted else { throw ClientError.invalidPayload }
            let session = try SessionProjection.summary(info)
            var status = SessionTabStatus.idle
            var since: Date?
            switch info.activity?.status {
            case nil:
                break
            case .running:
                guard info.activity?.since == nil else { throw ClientError.invalidPayload }
                status = .running
            case .awaitingResponse:
                guard let value = info.activity?.since, let date = date(value) else { throw ClientError.invalidPayload }
                status = .awaitingResponse
                since = date
            }
            if let previous = listed.last, AttentionOrder.rank(previous.status) > AttentionOrder.rank(status) {
                throw ClientError.invalidPayload
            }
            listed.append(ListedSession(session: session, status: status, waitingSince: since))
        }
        return listed
    }

    public func sessionActivity() async throws -> [String: SessionTabStatus] {
        let output = try await generatedOperation { try await api.getSessionActivity(headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        return try Self.activity(try response.body.json.sessions)
    }

    /// Gets the oldest pending interaction timestamp without listing sessions.
    public func sessionActivityByAttention() async throws -> [String: SessionAttentionActivity] {
        let output = try await generatedOperation {
            try await api.getSessionActivity(query: .init(detail: .attention),
                headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53))
        }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let report = try response.body.json
        let statuses = try Self.activity(report.sessions)
        guard report.detail == .attention else {
            guard report.sessions.allSatisfy({ $0.since == nil }) else { throw ClientError.invalidPayload }
            throw SessionActivityDetailNotServed()
        }
        var result: [String: SessionAttentionActivity] = [:]
        var previous: String?
        for entry in report.sessions {
            guard previous.map({ $0 < entry.sessionId }) != false, let status = statuses[entry.sessionId] else {
                throw ClientError.invalidPayload
            }
            let waitingSince: Date?
            if status == .awaitingResponse {
                guard let since = entry.since, let date = Self.date(since) else { throw ClientError.invalidPayload }
                waitingSince = date
            } else {
                guard entry.since == nil else { throw ClientError.invalidPayload }
                waitingSince = nil
            }
            result[entry.sessionId] = .init(status: status, waitingSince: waitingSince)
            previous = entry.sessionId
        }
        return result
    }

    /// Validates a reported activity list: distinct, well-formed session IDs,
    /// each working or awaiting a response.
    private static func activity(_ entries: [Components.Schemas.SessionActivityEntry]) throws -> [String: SessionTabStatus] {
        var statuses: [String: SessionTabStatus] = [:]
        for entry in entries {
            guard validHistorySession(entry.sessionId), statuses[entry.sessionId] == nil,
                  let status = SessionTabStatus(rawValue: entry.status), status != .idle else { throw ClientError.invalidPayload }
            statuses[entry.sessionId] = status
        }
        return statuses
    }

    public func history(_ id: String, before: String) async throws -> TranscriptHistoryPage {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              let cursor = UInt64(before), cursor > 0 else { throw ClientError.invalidPayload }
        let output = try await generatedOperation { try await api.getTranscriptPage(path: .init(sessionID: id), query: .init(before: String(cursor)), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let page: WireTranscriptPage = try generated(try response.body.json, as: WireTranscriptPage.self)
        return try TranscriptHistoryPage(page, sessionID: id, before: before)
    }

    public func messageHistory(_ id: String, before: String?) async throws -> ComposerMessageHistoryPage {
        guard Self.validHistorySession(id),
              before == nil || (before.flatMap(UInt64.init) ?? 0) > 0 else { throw ClientError.invalidPayload }
        let cursor = before.flatMap(Int.init)
        let output = try await generatedOperation { try await api.getMessagePage(path: .init(sessionID: id), query: .init(before: cursor, limit: 100, role: ["user"]), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let page: WireMessageHistoryPage = try generated(try response.body.json, as: WireMessageHistoryPage.self)
        let source = try page.validatedMessages(session: id, before: before)
        let entries = source.compactMap { message -> ComposerMessageHistoryEntry? in
            let text = SessionProjection.visibleText(message.content ?? []).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : .init(id: message.id, text: text)
        }
        return .init(entries: entries, nextCursor: page.nextCursor, hasMore: page.hasMore)
    }

    public func bashHistory(_ id: String, before: String?, limit: Int) async throws -> ComposerBashHistoryPage {
        guard Self.validHistorySession(id), (1...200).contains(limit),
              before == nil || (before.flatMap(UInt64.init) ?? 0) > 0 else { throw ClientError.invalidPayload }
        do {
            let output = try await generatedOperation { try await api.getBashHistory(path: .init(sessionID: id), query: .init(before: before.flatMap(Int.init), limit: limit), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
            guard case let .ok(response) = output else { throw Self.statusFailure(output) }
            let page: WireBashHistoryPage = try generated(try response.body.json, as: WireBashHistoryPage.self)
            return try ComposerBashHistoryPage(page, session: id, before: before)
        } catch let error as ClientError { throw error }
          catch { throw ClientError.invalidPayload }
    }

    private static func validHistorySession(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// Reads one snapshot. Callers that do not project the result keep
    /// `validate` so an invalid snapshot is rejected before partial use.
    private func wireSnapshot(_ id: String, validate: Bool = true) async throws -> WireSessionSnapshot {
        guard Self.validScratchpadSession(id), let version = Operations.GetSession.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else { throw ClientError.invalidPayload }
        let output = try await api.getSession(path: .init(sessionID: id), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: version))
        let response: Operations.GetSession.Output.Ok
        switch output {
        case .ok(let ok): response = ok
        // A session the server no longer has, such as a temporary session
        // after a restart, is 404 so callers can forget it.
        case .notFound: throw ClientError.http(404)
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented(let status, _): throw ClientError.http(status)
        }
        let snapshot: WireSessionSnapshot = try generated(try response.body.json, as: WireSessionSnapshot.self)
        guard snapshot.session.id == id, (snapshot.eventCursor ?? 0) >= 0 else { throw ClientError.invalidPayload }
        if validate { _ = try SessionProjection.snapshot(snapshot) }
        return snapshot
    }

    public func snapshot(_ id: String) async throws -> SessionExcerpt {
        try SessionProjection.snapshot(await wireSnapshot(id, validate: false))
    }

    public func listTerminals(session id: String) async throws -> [RemoteTerminalRecord] {
        guard let protocolVersion = Operations.ListTerminals.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output = try await api.listTerminals(
            path: .init(sessionID: id),
            headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion)
        )
        switch output {
        case .ok(let response):
            return try response.body.json.terminals.map(RemoteTerminalRecord.init)
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .undocumented(let code, _): throw ClientError.http(code)
        }
    }

    public func createTerminal(
        session id: String,
        directory: String?,
        command: [String]?,
        columns: UInt16?,
        lines: UInt16?
    ) async throws -> RemoteTerminalRecord {
        guard let protocolVersion = Operations.CreateTerminal.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let body = Components.Schemas.CreateTerminalInput(
            columns: columns.map(Int.init),
            command: command,
            directory: directory,
            lines: lines.map(Int.init)
        )
        let output = try await api.createTerminal(
            path: .init(sessionID: id),
            headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion),
            body: .json(body)
        )
        switch output {
        case .created(let response):
            return try RemoteTerminalRecord(response.body.json)
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .undocumented(let code, _): throw ClientError.http(code)
        }
    }

    public func warmTerminal(session id: String, directory: String?) async throws {
        guard let protocolVersion = Operations.WarmTerminal.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output = try await api.warmTerminal(
            path: .init(sessionID: id),
            headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion),
            body: .json(.init(directory: directory))
        )
        switch output {
        case .noContent, .notFound:
            return
        case .undocumented(let code, _) where code == 404 || code == 405:
            return
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .undocumented(let code, _): throw ClientError.http(code)
        }
    }

    public func deleteTerminal(session id: String, terminalID: String) async throws {
        guard let protocolVersion = Operations.DeleteTerminal.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output = try await api.deleteTerminal(
            path: .init(sessionID: id, terminalID: terminalID),
            headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion)
        )
        switch output {
        case .noContent: return
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict: throw ClientError.http(409)
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .undocumented(let code, _): throw ClientError.http(code)
        }
    }

    public func terminalAttachRequest(session id: String, terminalID: String) async throws -> URLRequest {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw ClientError.invalidPayload
        }
        switch components.scheme?.lowercased() {
        case "https", "wss": components.scheme = "wss"
        default: components.scheme = "ws"
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/v1/sessions/\(id)/terminals/\(terminalID)/attach"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw ClientError.invalidPayload }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(instance, forHTTPHeaderField: "X-Kit-Instance-ID")
        request.setValue(String(kitWireVersion), forHTTPHeaderField: "X-Kit-Protocol-Version")
        return request
    }

    public func terminalWebSocketTask(session id: String, terminalID: String) async throws -> URLSessionWebSocketTask {
        let request = try await terminalAttachRequest(session: id, terminalID: terminalID)
        // ServerClient resolves ephemeral HTTPClients (always for local homes,
        // and periodically rotated for remote servers), and HTTPClient.deinit
        // invalidates its own URLSession. Give the WebSocket task an independent
        // URLSession that cleans itself up once the task finishes.
        let configuration = session.configuration
        configuration.timeoutIntervalForRequest = .infinity
        configuration.timeoutIntervalForResource = .infinity
        let wsSession = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        let task = wsSession.webSocketTask(with: request)
        wsSession.finishTasksAndInvalidate()
        return task
    }

    public func scratchpad(session id: String) async throws -> ScratchpadRecord {
        guard Self.validScratchpadSession(id) else { throw ClientError.invalidPayload }
        guard let protocolVersion = Operations.GetScratchpad.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output = try await api.getScratchpad(
            path: .init(sessionID: id),
            headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion)
        )
        switch output {
        case .ok(let response): return try ScratchpadRecord(response.body.json)
        case .badRequest: throw ClientError.http(400)
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict(let response):
            switch try response.body.json.error {
            case .scratchpadMigrationRequired(let error): throw ScratchpadFailure.rejected(error.message)
            case .scratchpadUnsupported(let error): throw ScratchpadFailure.rejected(error.message)
            case .instanceMismatch: throw ClientError.http(409)
            }
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented(let status, _): throw ClientError.http(status)
        }
    }

    public func updateScratchpad(session id: String, content: String, expectedRevision: Int64) async throws -> ScratchpadRecord {
        guard Self.validScratchpadSession(id), expectedRevision > 0,
              ScratchpadRecord.validContent(content) else {
            throw ClientError.invalidPayload
        }
        guard let protocolVersion = Operations.UpdateScratchpad.Input.Headers.XKitProtocolVersionPayload(rawValue: kitWireVersion) else {
            throw ClientError.incompatible
        }
        let output = try await api.updateScratchpad(
            path: .init(sessionID: id),
            headers: .init(xKitInstanceID: instance, xKitProtocolVersion: protocolVersion),
            body: .json(.init(content: content, expectedRevision: String(expectedRevision)))
        )
        let result: ScratchpadRecord
        switch output {
        case .ok(let response): result = try ScratchpadRecord(response.body.json)
        case .badRequest(let response):
            switch try response.body.json.error {
            case .invalidRequest, .scratchpadInvalidContent: throw ClientError.http(400)
            }
        case .unauthorized: throw ClientError.http(401)
        case .forbidden: throw ClientError.http(403)
        case .notFound: throw ClientError.http(404)
        case .conflict(let response):
            switch try response.body.json.error {
            case .scratchpadRevisionConflict(let error):
                throw ScratchpadFailure.conflict(try ScratchpadRecord(error.details.scratchpad))
            case .scratchpadRevisionExhausted(let error): throw ScratchpadFailure.rejected(error.message)
            case .scratchpadMigrationRequired(let error): throw ScratchpadFailure.rejected(error.message)
            case .scratchpadUnsupported(let error): throw ScratchpadFailure.rejected(error.message)
            case .instanceMismatch: throw ClientError.http(409)
            }
        case .contentTooLarge(let response):
            switch try response.body.json.error {
            case .scratchpadTooLarge, .limitExceeded: throw ClientError.http(413)
            }
        case .misdirectedRequest: throw ClientError.http(421)
        case .upgradeRequired: throw ClientError.http(426)
        case .tooManyRequests: throw ClientError.http(429)
        case .internalServerError: throw ClientError.http(500)
        case .serviceUnavailable: throw ClientError.http(503)
        case .undocumented(let status, _): throw ClientError.http(status)
        }
        guard result.content == content,
              result.revision == expectedRevision || (expectedRevision < Int64.max && result.revision == expectedRevision + 1) else {
            throw ClientError.invalidPayload
        }
        return result
    }

    private static func validScratchpadSession(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    private struct StreamResync: Error {
        var idleStream: String? = nil
    }

    /// Upper bound on live transcript publication frequency. Each publication
    /// drives main-thread transcript projection, so per-batch delivery during
    /// streaming scales with transcript length.
    public static let liveDeliveryInterval: Duration = .milliseconds(100)

    public func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {
        try await watch(id, hosting: nil, receive: receive)
    }

    /// Watches the session; with `hosting`, on streams bound to that client
    /// plugin instance, which is attached again before each connection
    /// (ADR 0051).
    public func watch(_ id: String, hosting: ClientPluginHosting?,
               receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {
        try await watch(id, hosting: hosting, includeAssistantDraft: false) { session, _ in await receive(session) }
    }

    /// Optionally delivers provisional assistant prose beside, never inside, the transcript.
    public func watch(_ id: String, hosting: ClientPluginHosting?, includeAssistantDraft: Bool,
                      receive: @escaping @Sendable (SessionExcerpt, AssistantDraft?) async -> Void) async throws {
        let publisher = LatestValuePublisher<(SessionExcerpt, AssistantDraft?)>(interval: Self.liveDeliveryInterval) {
            await receive($0.0, $0.1)
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await publisher.run() }
            group.addTask {
                try await self.watchEvents(id, hosting: hosting, includeAssistantDraft: includeAssistantDraft) {
                    session, draft, live in await publisher.send((session, draft), coalesce: live)
                }
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    /// `live` marks per-batch event projections that may be coalesced;
    /// authoritative snapshots are delivered with `live == false`.
    private func watchEvents(_ id: String, hosting: ClientPluginHosting?, includeAssistantDraft: Bool,
                             receive: @escaping @Sendable (SessionExcerpt, AssistantDraft?, _ live: Bool) async -> Void) async throws {
        var rapidResyncs = 0
        var idleStream: String?
        while !Task.isCancelled {
            let started = ContinuousClock.now
            do {
                let generation = UUID().uuidString
                try await watchStream(id, hosting: hosting, includeAssistantDraft: includeAssistantDraft,
                                      replacingIdleStream: idleStream) { snapshot, draft, live in
                    var snapshot = snapshot
                    snapshot.watchGeneration = generation
                    await receive(snapshot, draft, live)
                }
                return
            } catch let resync as StreamResync {
                idleStream = resync.idleStream
                // The server can rotate or close its event stream at run boundaries.
                // Reattach from a fresh snapshot before reporting a connection failure.
                rapidResyncs = ContinuousClock.now - started > rapidResyncWindow ? 1 : rapidResyncs + 1
                guard rapidResyncs <= 3 else { throw ClientError.disconnected }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try Task.checkCancellation()
    }

    public func acceptedAnnotationMessage(session id: String, event: WireSessionEvent) async throws -> WireTranscriptMessage {
        guard let acceptedID = event.acceptedMessageId, let ids = event.annotationIds,
              !acceptedID.isEmpty, !ids.isEmpty else { throw ClientError.invalidPayload }
        let output = try await generatedOperation { try await api.getMessagePage(path: .init(sessionID: id), query: .init(limit: 100, role: ["user"]), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let page: WireMessageHistoryPage = try generated(try response.body.json, as: WireMessageHistoryPage.self)
        let messages = try page.validatedMessages(session: id, before: nil)
        guard let message = messages.first(where: { $0.id == acceptedID }),
              let notes = message.content?.flatMap({ $0.annotations ?? [] }), notes.count == ids.count,
              Set(notes.map(\.originalAnnotationId)) == Set(ids) else { throw ClientError.invalidPayload }
        return message
    }

    /// A turn's stored user message: the earliest of the turn's on the
    /// latest page of user messages. Nil when it isn't there.
    func storedUserMessage(session id: String, turn: String) async throws -> WireTranscriptMessage? {
        let output = try await generatedOperation { try await api.getMessagePage(path: .init(sessionID: id), query: .init(limit: 20, role: ["user"]), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        let page: WireMessageHistoryPage = try generated(try response.body.json, as: WireMessageHistoryPage.self)
        // Newest first, so the turn's prompt is its last.
        return try page.validatedMessages(session: id, before: nil).last { $0.turnId == turn }
    }

    /// What a watch reads: the event stream's chunks, and the stored user
    /// messages and unlisted tasks it reads beside them.
    private enum WatchInput: Sendable {
        case chunk(ArraySlice<UInt8>)
        case userMessage(turn: String, WireTranscriptMessage)
        /// Tasks a snapshot didn't list, read for the snapshot of a listing
        /// generation.
        case tasks(generation: Int, [BackgroundTaskRecord])
    }

    /// Starts reading the tasks `snapshot` didn't list when it says there
    /// are more, for listing `generation`.
    private func listUnlistedTasks(_ id: String, after snapshot: WireSessionSnapshot, generation: Int,
                                   into input: AsyncThrowingStream<WatchInput, Error>.Continuation) -> Task<Void, Never>? {
        guard snapshot.moreTasks == true else { return nil }
        return Task { await self.readUnlistedTasks(id) { input.yield(.tasks(generation: generation, $0)) } }
    }

    private func watchStream(_ id: String, hosting: ClientPluginHosting?, includeAssistantDraft: Bool,
                             replacingIdleStream: String?,
                             receive: @escaping @Sendable (SessionExcerpt, AssistantDraft?, _ live: Bool) async -> Void) async throws {
        // A plugin the server refuses doesn't stop the session's own stream.
        let bound = await attachHosting(hosting, session: id)
        var snapshot = try await wireSnapshot(id, validate: false)
        var projection = try SessionEventProjection(snapshot)
        await receive(projection.session, nil, false)
        var annotationGate = LiveAnnotationGate()
        var drafts = AssistantDraftEligibility()
        let traceDraft = includeAssistantDraft && ProcessInfo.processInfo.environment["KIT_TRACE_ASSISTANT_DRAFT"] == "1"
        let draftLog = Logger(subsystem: "com.akonwi.kit.transcript", category: "draft")
        func deliverLive() async {
            let draft = drafts.draftID.flatMap { projection.assistantDraft(for: $0) }
            if traceDraft, let draft { draftLog.notice("watch delivered draft bytes=\(draft.text.utf8.count, privacy: .public)") }
            await receive(projection.session, draft, true)
        }
        let stream = snapshot.eventStreamId ?? ""
        // A new run rotates the idle journal. Its start can already be in the
        // replacement snapshot's replay even on a continuously attached watch.
        let newTurnReplay = includeAssistantDraft && replacingIdleStream.map { $0 != stream } == true
            && !stream.isEmpty && snapshot.activeTurnId != nil && snapshot.eventReplayAvailable == true
        func resyncAtRotation() -> StreamResync {
            StreamResync(idleStream: !stream.isEmpty && snapshot.activeTurnId == nil ? stream : nil)
        }
        var cursor = snapshot.eventReplayAvailable == true ? snapshot.eventReplayFrom ?? 0 : snapshot.eventCursor ?? 0
        guard let after = Int(exactly: cursor) else { throw ClientError.invalidPayload }
        // The last sequence this connection received. A refresh can move
        // `cursor` past events the stream has not delivered yet.
        var streamed = cursor
        let response = try await openEventStream(id, stream: stream, after: after, hosting: bound)
        let body = try response.body.textEventStream
        var parser = SSEParser()
        // The body is read one chunk ahead of the loop, which also wakes for
        // the stored user messages it reads beside the stream.
        let (inputs, input) = AsyncThrowingStream.makeStream(of: WatchInput.self)
        let (demands, demand) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let reader = Task {
            do {
                var next = demands.makeAsyncIterator()
                for try await chunk in body {
                    input.yield(.chunk(chunk))
                    guard await next.next() != nil else { return }
                }
                input.finish()
            } catch {
                input.finish(throwing: error)
            }
        }
        // One read per turn, ended with the watch.
        var reads: [String: Task<Void, Never>] = [:]
        var readTurns: [String] = []
        var latestUserTurn: String?
        // A snapshot lists a page of running and undelivered tasks at most;
        // the rest are read beside the stream, again after each refresh
        // that still lists only some. A refresh discards earlier reads.
        var listingGeneration = 0
        var listing = listUnlistedTasks(id, after: snapshot, generation: listingGeneration, into: input)
        defer {
            reader.cancel()
            demand.finish()
            input.finish()
            for read in reads.values { read.cancel() }
            listing?.cancel()
        }
        for try await item in inputs {
            let chunk: ArraySlice<UInt8>
            switch item {
            case .userMessage(let turn, let message):
                reads[turn] = nil
                if projection.acceptUserMessage(message, turn: turn), !annotationGate.holding {
                    await deliverLive()
                }
                continue
            case .tasks(let generation, let tasks):
                if generation == listingGeneration, projection.noteTasks(tasks), !annotationGate.holding {
                    await deliverLive()
                }
                continue
            case .chunk(let value):
                chunk = value
            }
            defer { demand.yield(()) }
            for byte in chunk {
                try Task.checkCancellation()
                guard let frame = try parser.append(byte) else { continue }
                if frame.event == "session.resync" { throw resyncAtRotation() }
                guard frame.event == "session.events" else { throw ClientError.invalidPayload }
                let batch = try JSONDecoder().decode(WireSessionEventBatch.self, from: frame.data)
                let updated: Int64
                do { updated = try EventCursor.accept(batch, session: id, stream: stream, cursor: cursor) }
                catch ClientError.disconnected { throw StreamResync() }
                if let bound {
                    for event in batch.events ?? [] where event.sequence > streamed {
                        if let call = ClientPluginCallEvent(event, instance: bound.instanceID) { await bound.receive(call) }
                    }
                }
                // A refresh snapshot covers transcript events it already holds,
                // but never page requests, so one it covers still opens when it
                // arrives live on this stream.
                var requested = false
                for event in batch.events ?? [] where event.sequence > streamed && event.sequence <= cursor && event.kind == .value30 {
                    try projection.apply(event, receivedAt: Date())
                    requested = true
                }
                streamed = max(streamed, batch.events?.last?.sequence ?? streamed, updated)
                guard updated > cursor else {
                    if requested { await deliverLive() }
                    continue
                }
                var refresh = false
                var refreshSubagents = false
                var applied: [WireSessionEvent] = []
                var submissions: [WireSessionEvent] = []
                // Turns whose live message has only its text, to read stored.
                var userTurns: [String] = []
                for event in batch.events ?? [] where event.sequence > cursor {
                    applied.append(event)
                    if event.kind.rawValue == "user.message.added", let turn = event.turnId {
                        latestUserTurn = turn
                        // A server that sends the message's content needs no read.
                        if event.content == nil { userTurns.append(turn) }
                    }
                    if event.kind.rawValue == "annotation.submitted" {
                        submissions.append(event)
                        // A submission brings its message on its own.
                        if let turn = latestUserTurn {
                            userTurns.removeAll { $0 == turn }
                            reads[turn]?.cancel()
                            reads[turn] = nil
                        }
                    }
                    refreshSubagents = refreshSubagents || event.kind.rawValue == "subagent.changed"
                    let newEvent = event.sequence > (snapshot.eventCursor ?? 0)
                    try projection.apply(event, receivedAt: newEvent ? Date() : nil)
                    if includeAssistantDraft {
                        drafts.apply(event, after: snapshot.eventCursor, newTurnReplay: newTurnReplay)
                        if traceDraft && ["assistant.started", "assistant.text.delta", "assistant.completed"].contains(event.kind.rawValue) {
                            draftLog.notice("watch event \(event.kind.rawValue, privacy: .public) sequence=\(event.sequence, privacy: .public) boundary=\(snapshot.eventCursor ?? -1, privacy: .public) rotated=\(newTurnReplay, privacy: .public) eligible=\(drafts.draftID != nil, privacy: .public)")
                        }
                    }
                    cursor = event.sequence
                    refresh = refresh || (newEvent
                        && ["turn.completed", "compaction.completed"].contains(event.kind.rawValue))
                }
                cursor = updated
                let publish = annotationGate.shouldPublish(applied)
                if annotationGate.releasedOrdinaryCandidate {
                    projection.clearAnnotationPreviewCandidate()
                }
                for event in submissions {
                    do {
                        let message = try await acceptedAnnotationMessage(session: id, event: event)
                        try projection.acceptAnnotationMessage(message, ids: event.annotationIds ?? [])
                    } catch is CancellationError { throw CancellationError() }
                    catch let error as URLError where error.code == .cancelled { throw error }
                    catch {
                        if Task.isCancelled { throw CancellationError() }
                        // Never publish the synthetic preview. Reconcile immediately
                        // if the accepted message cannot be read or validated.
                        projection.discardAnnotationPreview()
                        refresh = true
                    }
                }
                // Hold a possible synthetic user preview across frames. The
                // accepted message above replaces it before any publication.
                if publish { await deliverLive() }
                if refreshSubagents && !refresh {
                    let metadata = try await wireSnapshot(id)
                    guard metadata.eventStreamId == stream, (metadata.eventCursor ?? 0) >= cursor else { throw ClientError.disconnected }
                    try projection.updateSubagents(metadata)
                    await receive(projection.session, drafts.draftID.flatMap { projection.assistantDraft(for: $0) }, false)
                }
                if refresh {
                    snapshot = try await wireSnapshot(id, validate: false)
                    guard snapshot.eventStreamId == stream, (snapshot.eventCursor ?? 0) >= cursor else { throw StreamResync() }
                    // If another turn has already started, reattach using its replay boundary.
                    guard snapshot.activeTurnId == nil else { throw StreamResync() }
                    projection = try SessionEventProjection(snapshot, turnEnd: projection.turnEnd,
                        liveCompletions: projection.liveCompletions, requestedPages: projection.session.requestedPages)
                    annotationGate = LiveAnnotationGate()
                    drafts = AssistantDraftEligibility()
                    cursor = snapshot.eventCursor ?? cursor
                    listing?.cancel()
                    listingGeneration += 1
                    listing = listUnlistedTasks(id, after: snapshot, generation: listingGeneration, into: input)
                    await receive(projection.session, nil, false)
                }
                let plain = plainTurns.withLock { $0 }
                for turn in userTurns where !readTurns.contains(turn) && !plain.contains(turn)
                    && projection.session.messages.contains(where: { $0.id == "live-user-" + turn }) {
                    readTurns.append(turn)
                    if readTurns.count > Self.plainTurnLimit { reads.removeValue(forKey: readTurns.removeFirst())?.cancel() }
                    // One try: a failure leaves the row to the turn's end.
                    reads[turn] = Task {
                        guard let message = try? await storedUserMessage(session: id, turn: turn),
                              !Task.isCancelled else { return }
                        input.yield(.userMessage(turn: turn, message))
                    }
                }
            }
        }
        try Task.checkCancellation()
        throw StreamResync()
    }
}

extension HTTPClient {
    /// Attaches the hosted instance, or returns nil when the server refuses
    /// it, so the session is still watched without it.
    fileprivate func attachHosting(_ hosting: ClientPluginHosting?, session id: String) async -> ClientPluginHosting? {
        guard let hosting else { return nil }
        do {
            try await attachClientPlugin(session: id, instance: hosting.instanceID, input: hosting.declaration)
            return hosting
        } catch {
            if !(error is CancellationError) { hosting.refused(error) }
            return nil
        }
    }

    /// Opens the event stream, bound to `hosting`'s instance when given. A
    /// stream the server won't bind opens unbound, so a lost instance never
    /// stops the session's own stream.
    fileprivate func openEventStream(_ id: String, stream: String, after: Int,
                                     hosting: ClientPluginHosting?) async throws -> Operations.StreamSessionEvents.Output.Ok {
        let headers = Operations.StreamSessionEvents.Input.Headers(xKitInstanceID: instance, xKitProtocolVersion: ._53)
        if let hosting {
            do {
                let output = try await generatedOperation { try await api.streamSessionEvents(path: .init(sessionID: id), query: .init(stream: stream, after: after, clientPlugin: hosting.instanceID), headers: headers) }
                guard case let .ok(response) = output else { throw Self.statusFailure(output) }
                return response
            } catch ClientError.http(let status) where ![401, 403].contains(status) {
                hosting.refused(ClientError.http(status))
            }
        }
        let output = try await generatedOperation { try await api.streamSessionEvents(path: .init(sessionID: id), query: .init(stream: stream, after: after), headers: headers) }
        guard case let .ok(response) = output else { throw Self.statusFailure(output) }
        return response
    }

    public func attachClientPlugin(session id: String, instance instanceID: String, input: WireAttachClientPluginInput) async throws {
        guard ClientPluginHosting.validInstanceID(instanceID) else { throw ClientError.invalidPayload }
        let body: Components.Schemas.AttachClientPluginInput = try generated(input, as: Components.Schemas.AttachClientPluginInput.self)
        let output = try await generatedOperation { try await api.attachClientPlugin(path: .init(sessionID: id, instanceID: instanceID), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53), body: .json(body)) }
        guard case .noContent = output else { throw Self.statusFailure(output) }
    }

    public func detachClientPlugin(session id: String, instance instanceID: String) async throws {
        guard ClientPluginHosting.validInstanceID(instanceID) else { throw ClientError.invalidPayload }
        let output = try await generatedOperation { try await api.detachClientPlugin(path: .init(sessionID: id, instanceID: instanceID), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53)) }
        guard case .noContent = output else { throw Self.statusFailure(output) }
    }

    public func completeClientPluginCall(session id: String, instance instanceID: String, call: String,
                                  result: WireCompleteClientPluginCallInput) async throws {
        guard ClientPluginHosting.validInstanceID(instanceID), ClientPluginHosting.validCallID(call) else { throw ClientError.invalidPayload }
        let body: Components.Schemas.CompleteClientPluginCallInput = try generated(result, as: Components.Schemas.CompleteClientPluginCallInput.self)
        let output = try await generatedOperation { try await api.completeClientPluginCall(path: .init(sessionID: id, instanceID: instanceID, callID: call), headers: .init(xKitInstanceID: instance, xKitProtocolVersion: ._53), body: .json(body)) }
        guard case .noContent = output else { throw Self.statusFailure(output) }
    }
}

public struct SSEParser {
    public struct Frame {
        public let event: String
        public let data: Data

        public init(event: String, data: Data) {
            self.event = event
            self.data = data
        }
    }
    private var line = Data()
    private var data = Data()
    private var event = ""

    public init() {}
    public mutating func append(_ byte: UInt8) throws -> Frame? {
        guard line.count + data.count < 2 * 1024 * 1024 else { throw ClientError.oversized }
        if byte != 10 { line.append(byte); return nil }
        defer { line.removeAll(keepingCapacity: true) }
        if line.last == 13 { line.removeLast() }
        guard let text = String(data: line, encoding: .utf8) else { throw ClientError.invalidPayload }
        if text.isEmpty {
            defer { data.removeAll(keepingCapacity: true); event = "" }
            return data.isEmpty ? nil : Frame(event: event, data: data)
        }
        if text.hasPrefix("event:") { event = String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        if text.hasPrefix("data:") {
            if !data.isEmpty { data.append(10) }
            let value = text.dropFirst(5)
            data.append(contentsOf: (value.first == " " ? value.dropFirst() : value).utf8)
        }
        return nil
    }
}

public struct EventCursor {
    public static func accept(_ batch: WireSessionEventBatch, session: String, stream: String, cursor: Int64) throws -> Int64 {
        guard batch.resyncRequired != true, batch.streamId == stream else { throw ClientError.disconnected }
        var next = cursor
        for event in batch.events ?? [] {
            guard event.sessionId == session, event.streamId == stream, event.sequence > 0 else { throw ClientError.invalidPayload }
            if event.sequence <= next { continue }
            guard event.sequence == next + 1 else { throw ClientError.disconnected }
            next = event.sequence
        }
        return next
    }

    public init() {
    }
}

// MARK: Providers

extension HTTPClient {
    public func providers() async throws -> [ProviderInfo] {
        let output = try await generatedOperation { try await api.listProviders(headers: .init(xKitInstanceID: instance)) }
        guard case let .ok(response) = output else { throw Self.providerFailure(output) }
        return try response.body.json.providers.map { info in
            guard Self.validProviderID(info.id), !info.name.isEmpty, ["store", "environment"].contains(info.source) else { throw ClientError.invalidPayload }
            return ProviderInfo(id: info.id, name: info.name, methods: info.methods.compactMap(ProviderLoginMethod.init(rawValue:)),
                                configured: info.configured, fromEnvironment: info.source == "environment")
        }
    }

    public func startLogin(provider: String, method: ProviderLoginMethod) async throws -> ProviderLogin {
        guard Self.validProviderID(provider), method != .apiKey,
              let payload = Components.Schemas.StartLoginInput.MethodPayload(rawValue: method.rawValue) else { throw MutationNotSent(reason: "Invalid provider sign-in.") }
        let output = try await generatedOperation {
            try await api.startProviderLogin(headers: .init(xKitInstanceID: instance), body: .json(.init(method: payload, provider: provider)))
        }
        guard case let .created(response) = output else { throw Self.providerFailure(output) }
        return try Self.projectLogin(try response.body.json)
    }

    public func login(_ id: String, wait: Int) async throws -> ProviderLogin {
        guard Self.validLoginID(id) else { throw ClientError.invalidPayload }
        let output = try await generatedOperation {
            try await api.getProviderLogin(path: .init(loginID: id), query: .init(waitSeconds: max(0, min(wait, 25))),
                                           headers: .init(xKitInstanceID: instance))
        }
        guard case let .ok(response) = output else { throw Self.providerFailure(output) }
        return try Self.projectLogin(try response.body.json)
    }

    public func submitAuthorization(login: String, _ authorization: String) async throws {
        let value = authorization.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validLoginID(login), !value.isEmpty, value.utf8.count <= 8 * 1024 else { throw MutationNotSent(reason: "Paste the code from the browser.") }
        let output = try await generatedOperation {
            try await api.submitProviderLoginAuthorization(path: .init(loginID: login), headers: .init(xKitInstanceID: instance),
                                                           body: .json(.init(authorization: value)))
        }
        guard case .noContent = output else { throw Self.providerFailure(output) }
    }

    public func cancelLogin(_ id: String) async throws {
        guard Self.validLoginID(id) else { throw ClientError.invalidPayload }
        let output = try await generatedOperation { try await api.cancelProviderLogin(path: .init(loginID: id), headers: .init(xKitInstanceID: instance)) }
        switch output {
        case .noContent, .notFound: return
        default: throw Self.providerFailure(output)
        }
    }

    public func setAPIKey(provider: String, _ key: String) async throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validProviderID(provider), !value.isEmpty, value.utf8.count <= 4 << 10 else { throw MutationNotSent(reason: "Enter an API key.") }
        let output = try await generatedOperation {
            try await api.setProviderAPIKey(path: .init(providerID: provider), headers: .init(xKitInstanceID: instance),
                                            body: .json(.init(apiKey: value)))
        }
        guard case .noContent = output else { throw Self.providerFailure(output) }
    }

    public func signOut(provider: String) async throws {
        guard Self.validProviderID(provider) else { throw MutationNotSent(reason: "Invalid provider.") }
        let output = try await generatedOperation {
            try await api.deleteProviderCredentials(path: .init(providerID: provider), headers: .init(xKitInstanceID: instance))
        }
        guard case .noContent = output else { throw Self.providerFailure(output) }
    }

    private static func validProviderID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-" }
    }

    private static func validLoginID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    private static func projectLogin(_ login: Components.Schemas.ProviderLogin) throws -> ProviderLogin {
        guard validLoginID(login.id), validProviderID(login.provider),
              let method = ProviderLoginMethod(rawValue: login.method.rawValue),
              let state = ProviderLogin.State(rawValue: login.state.rawValue) else { throw ClientError.invalidPayload }
        var device: ProviderLogin.Device?
        if let instructions = login.device {
            guard let url = URL(string: instructions.verificationUri), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  !instructions.userCode.isEmpty, instructions.userCode.count <= 64 else { throw ClientError.invalidPayload }
            device = .init(userCode: instructions.userCode, verificationURL: url, expiresAt: Self.date(instructions.expiresAt))
        }
        var authorization: URL?
        var redirect: URL?
        if let browser = login.browser {
            guard let url = URL(string: browser.authorizationUrl), url.scheme?.lowercased() == "https" else { throw ClientError.invalidPayload }
            authorization = url
            // Any other redirect can't be received here; the user pastes it.
            redirect = LoopbackRedirect.address(browser.redirectUri)
        }
        return ProviderLogin(id: login.id, provider: login.provider, method: method, state: state, device: device,
                             authorizationURL: authorization, redirectURI: redirect, failure: login.failure.flatMap { $0.isEmpty ? nil : String($0.prefix(2048)) },
                             expiresAt: Self.date(login.expiresAt))
    }

    private static func date(_ value: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    /// The status of each generated error response case, by case name.
    private static let failureStatuses = ["badRequest": 400, "unauthorized": 401, "forbidden": 403, "notFound": 404, "conflict": 409,
                                          "preconditionFailed": 412, "contentTooLarge": 413, "unsupportedMediaType": 415, "rangeNotSatisfiable": 416, "misdirectedRequest": 421,
                                          "unprocessableContent": 422, "upgradeRequired": 426, "tooManyRequests": 429,
                                          "internalServerError": 500, "serviceUnavailable": 503]

    /// The error for a response other than the one an operation expects:
    /// `ClientError.http` with the response's status, documented or not, so
    /// callers can tell a refusal from a broken answer. Any other success
    /// is `ClientError.invalidPayload`.
    private static func statusFailure(_ output: Any) -> Error {
        guard let child = Mirror(reflecting: output).children.first, let label = child.label else { return ClientError.invalidPayload }
        if label == "undocumented", let code = Mirror(reflecting: child.value).children.first?.value as? Int { return ClientError.http(code) }
        return failureStatuses[label].map { ClientError.http($0) } ?? ClientError.invalidPayload
    }

    /// The server's explanation of a refused provider request, or its status.
    /// The error for a response a provider or settings request didn't
    /// expect: the server's explanation when it gave one, made into an error
    /// by `explained`, or the status.
    private static func providerFailure(_ output: Any, explained: (String) -> any Error = { ProviderRequestFailed(message: $0) }) -> Error {
        guard let child = Mirror(reflecting: output).children.first, let label = child.label else { return ClientError.invalidPayload }
        if label == "undocumented", let code = Mirror(reflecting: child.value).children.first?.value as? Int { return ClientError.http(code) }
        let status = failureStatuses[label] ?? 0
        if status == 401 || status == 403 { return ClientError.http(status) }
        if let message = errorMessage(in: child.value) { return explained(message) }
        return status == 0 ? ClientError.invalidPayload : ClientError.http(status)
    }

    /// Finds the `error.message` of an error response's JSON body.
    private static func errorMessage(in response: Any) -> String? {
        struct Envelope: Decodable { struct Failure: Decodable { let message: String }; let error: Failure }
        var value: Any? = Mirror(reflecting: response).children.first { $0.label == "body" }?.value
        for _ in 0..<3 {
            guard let current = value else { return nil }
            if let encodable = current as? any Encodable,
               let data = try? JSONEncoder().encode(encodable),
               let envelope = try? JSONDecoder().decode(Envelope.self, from: data) {
                let message = envelope.error.message.trimmingCharacters(in: .whitespacesAndNewlines)
                return message.isEmpty ? nil : String(message.prefix(1024))
            }
            value = Mirror(reflecting: current).children.first?.value
        }
        return nil
    }
}

// MARK: Server settings

extension HTTPClient {
    public func serverSettings() async throws -> ServerSettings {
        let output = try await generatedOperation { try await api.getServerSettings(headers: .init(xKitInstanceID: instance)) }
        guard case let .ok(response) = output else { throw Self.providerFailure(output, explained: ServerSettingsFailed.init) }
        return try Self.projectSettings(try response.body.json)
    }

    public func updateServerSettings(_ change: ServerSettingsChange) async throws -> ServerSettings {
        var input = Components.Schemas.UpdateServerSettingsInput()
        switch change {
        case .defaultModel(let model):
            guard model.isEmpty || Self.validModel(model) else { throw MutationNotSent(reason: "Choose a model with an exact provider/model identifier.") }
            input.defaultModel = model
        case .compactionModel(let model):
            guard model.isEmpty || Self.validModel(model) else { throw MutationNotSent(reason: "Choose a model with an exact provider/model identifier.") }
            input.compactionModel = model
        case .contextWindow(let model, let tokens):
            guard Self.validModel(model), tokens.map({ $0 > 0 && $0 <= 100_000_000 }) ?? true else {
                throw MutationNotSent(reason: "Enter a positive whole number of tokens.")
            }
            input.modelOverrides = [.init(contextWindow: tokens ?? 0, model: model)]
        case .promptCacheRetention(let retention):
            input.promptCacheRetention = retention == .long ? .long : .short
        case .readClaudeConfigs(let enabled):
            input.readClaudeConfigs = enabled
        case .mcpCodeMode(let enabled):
            input.mcpCodeMode = enabled
        }
        let output = try await generatedOperation { try await api.updateServerSettings(headers: .init(xKitInstanceID: instance), body: .json(input)) }
        guard case let .ok(response) = output else { throw Self.providerFailure(output, explained: ServerSettingsFailed.init) }
        return try Self.projectSettings(try response.body.json)
    }

    /// An exact provider/model selector, as the contract accepts it.
    private static func validModel(_ value: String) -> Bool {
        let parts = value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.trimmingCharacters(in: .whitespacesAndNewlines) == $0 }
    }

    private static func projectSettings(_ settings: Components.Schemas.ServerSettings) throws -> ServerSettings {
        let models = [settings.defaultModel, settings.compactionModel, settings.newSessionModel].compactMap { $0 }
        guard models.allSatisfy(validModel), settings.modelOverrides.count <= 256,
              Set(settings.modelOverrides.map(\.model)).count == settings.modelOverrides.count,
              settings.modelOverrides.allSatisfy({ validModel($0.model) && $0.contextWindow > 0 }) else { throw ClientError.invalidPayload }
        return ServerSettings(
            defaultModel: settings.defaultModel ?? "", compactionModel: settings.compactionModel ?? "",
            contextWindows: Dictionary(uniqueKeysWithValues: settings.modelOverrides.map { ($0.model, $0.contextWindow) }),
            promptCacheRetention: settings.promptCacheRetention == .long ? .long : .short,
            readClaudeConfigs: settings.readClaudeConfigs, mcpCodeMode: settings.mcpCodeMode ?? true,
            newSessionModel: settings.newSessionModel ?? "")
    }
}
