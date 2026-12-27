#if DEBUG
import Foundation
import KitClient

/// Errors raised by `StubServer` for endpoints a scenario has not configured.
enum StubError: LocalizedError {
    case unimplemented(String)

    var errorDescription: String? {
        switch self {
        case .unimplemented(let operation): "StubServer has not implemented \(operation)."
        }
    }
}

/// In-memory device token store used by UI test scenarios instead of Keychain.
final class StubDeviceTokens: DeviceTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DeviceCredential: (token: String, url: String)] = [:]

    func token(for credential: DeviceCredential, url: String) -> String? {
        lock.withLock { entries[credential].flatMap { $0.url == url ? $0.token : nil } }
    }

    func save(_ token: String, for credential: DeviceCredential, url: String) throws {
        lock.withLock { entries[credential] = (token, url) }
    }

    func delete(_ credential: DeviceCredential) throws {
        _ = lock.withLock { entries.removeValue(forKey: credential) }
    }
}

/// An in-memory Kit server for Debug UI tests.
///
/// Holds live session snapshots and active stream subscribers so mutations
/// (`submit`, `respond`, `publish`, etc.) deliver updated `SessionExcerpt`
/// snapshots to `SessionFeed` just like a real server stream.
actor StubServer {
    typealias PromptHandler = @Sendable (StubServer, String, WirePromptInput) async -> Void
    typealias InteractionHandler = @Sendable (StubServer, String, WireInteractionResponse) async -> Void

    let serverID: String
    let kitVersion: String

    private var order: [String]
    private var sessionsByID: [String: SessionExcerpt]
    private var watchers: [String: [UUID: @Sendable (SessionExcerpt) async -> Void]] = [:]
    private var nextTurn = 1
    private var nextMessage = 1
    private var nextBashSequence: Int64 = 1
    private var bashExecutions: [String: BashExecution] = [:]

    private var onPrompt: PromptHandler?
    private var onInteraction: InteractionHandler?

    init(
        serverID: String = "studio",
        kitVersion: String = "0.80.0",
        sessions: [SessionExcerpt],
        onPrompt: PromptHandler? = nil,
        onInteraction: InteractionHandler? = nil
    ) {
        self.serverID = serverID
        self.kitVersion = kitVersion
        self.order = sessions.map(\.id)
        self.sessionsByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        self.onPrompt = onPrompt
        self.onInteraction = onInteraction
    }

    // MARK: Reading

    func allSessions() -> [SessionExcerpt] {
        order.compactMap { sessionsByID[$0] }
    }

    func attentionListing() -> AttentionListing {
        let listed = allSessions().map { session -> KitClient.ListedSession in
            let status: SessionTabStatus
            if let pending = session.pendingInteractions, !pending.isEmpty {
                status = .awaitingResponse
            } else if session.activeRunID != nil {
                status = .running
            } else {
                status = session.tabStatus ?? .idle
            }
            let waitingSince = status == .awaitingResponse ? Date() : nil
            return KitClient.ListedSession(session: session, status: status, waitingSince: waitingSince)
        }
        return .ordered(listed)
    }

    func activity() -> [String: SessionTabStatus] {
        var result: [String: SessionTabStatus] = [:]
        for session in allSessions() {
            if let pending = session.pendingInteractions, !pending.isEmpty {
                result[session.id] = .awaitingResponse
            } else if session.activeRunID != nil {
                result[session.id] = .running
            }
        }
        return result
    }

    func snapshot(_ id: String) throws -> SessionExcerpt {
        guard let session = sessionsByID[id] else { throw ClientError.missingSession }
        return session
    }

    func status() -> ServerStatus {
        ServerStatus(kitVersion: kitVersion, sessions: order.count)
    }

    // MARK: Watching

    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {
        let initial = try snapshot(id)
        let token = UUID()
        watchers[id, default: [:]][token] = receive
        await receive(initial)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in
                // Stays open until the watcher task is cancelled, matching SSE behavior.
            }
        } onCancel: {
            Task { await self.removeWatcher(id: id, token: token) }
        }
    }

    private func removeWatcher(id: String, token: UUID) {
        watchers[id]?.removeValue(forKey: token)
    }

    // MARK: Mutating & publishing

    func update(_ id: String, _ mutate: (inout SessionExcerpt) -> Void) async {
        guard var session = sessionsByID[id] else { return }
        mutate(&session)
        await publish(session)
    }

    func publish(_ session: SessionExcerpt) async {
        if sessionsByID[session.id] == nil {
            order.insert(session.id, at: 0)
        }
        sessionsByID[session.id] = session
        let listeners = Array((watchers[session.id] ?? [:]).values)
        for deliver in listeners {
            await deliver(session)
        }
    }

    func makeMessageID() -> String {
        defer { nextMessage += 1 }
        return "stub_msg_\(nextMessage)"
    }

    // MARK: Prompt & interaction flow

    func submit(_ id: String, input: WirePromptInput) async throws -> WirePromptSubmission {
        guard var session = sessionsByID[id] else { throw ClientError.missingSession }
        let turnID = "stub_turn_\(nextTurn)"
        nextTurn += 1

        let userMessage = TranscriptMessage(id: makeMessageID(), role: "user", text: input.text, tools: [])
        session.messages.append(userMessage)
        session.activeRunID = turnID
        session.observedTurns = (session.observedTurns ?? []) + [turnID]
        session.lastActivity = ISO8601DateFormatter().string(from: Date())
        await publish(session)

        if let onPrompt {
            Task { await onPrompt(self, id, input) }
        }

        return WirePromptSubmission(
            reservation: WireTurnReservation(sessionId: id, turnId: turnID),
            queued: false,
            queue: WireFollowUpQueue(count: 0, previews: nil, annotationIds: nil)
        )
    }

    func respond(_ id: String, input: WireInteractionResponse) async throws {
        guard var session = sessionsByID[id] else { throw ClientError.missingSession }
        session.pendingInteractions?.removeAll { $0.id == input.requestId }
        await publish(session)

        if let onInteraction {
            Task { await onInteraction(self, id, input) }
        }
    }

    func abort(_ id: String) async throws {
        await update(id) { session in
            session.activeRunID = nil
            session.activity = nil
            session.pendingInteractions = nil
        }
    }

    func rename(_ id: String, name: String) async throws -> SessionExcerpt {
        guard var session = sessionsByID[id] else { throw ClientError.missingSession }
        session.title = name
        await publish(session)
        return session
    }

    func delete(_ id: String) async throws {
        order.removeAll { $0 == id }
        sessionsByID.removeValue(forKey: id)
    }

    // MARK: Shell commands (BashClient)

    func startBash(_ id: String, input: WireBashExecutionInput) async throws -> BashExecution {
        guard var session = sessionsByID[id] else { throw ClientError.missingSession }
        let execID = input.executionId.hasPrefix("bash_") ? input.executionId : "bash_\(nextBashSequence)"
        let sequence = nextBashSequence
        nextBashSequence += 1
        let now = ISO8601DateFormatter().string(from: Date())
        let command = input.command.trimmingCharacters(in: .whitespacesAndNewlines)

        let wire: WireBashExecution
        if command.hasPrefix("sleep ") {
            wire = WireBashExecution(
                id: execID,
                sessionId: id,
                sequence: sequence,
                command: input.command,
                status: .value0,
                output: nil,
                exitCode: nil,
                excludeFromContext: input.excludeFromContext,
                truncated: nil,
                timedOut: nil,
                errorMessage: nil,
                startedAt: now,
                completedAt: nil
            )
        } else if let exitCode = Self.parsedExitCode(in: command) {
            wire = WireBashExecution(
                id: execID,
                sessionId: id,
                sequence: sequence,
                command: input.command,
                status: .value1,
                output: Self.simulatedOutput(for: command),
                exitCode: exitCode,
                excludeFromContext: input.excludeFromContext,
                truncated: false,
                timedOut: false,
                errorMessage: nil,
                startedAt: now,
                completedAt: now
            )
        } else {
            wire = WireBashExecution(
                id: execID,
                sessionId: id,
                sequence: sequence,
                command: input.command,
                status: .value1,
                output: Self.simulatedOutput(for: command),
                exitCode: 0,
                excludeFromContext: input.excludeFromContext,
                truncated: false,
                timedOut: false,
                errorMessage: nil,
                startedAt: now,
                completedAt: now
            )
        }

        let execution = try BashExecution(wire, session: id)
        bashExecutions[execID] = execution
        if execution.running {
            session.activeBashID = execID
        }
        session.messages.append(execution.message)
        session.lastActivity = now
        await publish(session)
        return execution
    }

    func bash(_ id: String, executionID: String) throws -> BashExecution {
        guard let execution = bashExecutions[executionID] else { throw ClientError.http(404) }
        return execution
    }

    func abortBash(_ id: String, executionID: String) async throws {
        guard var session = sessionsByID[id], let current = bashExecutions[executionID] else { return }
        let now = ISO8601DateFormatter().string(from: Date())
        let wire = WireBashExecution(
            id: current.id,
            sessionId: id,
            sequence: nextBashSequence,
            command: current.command,
            status: .value3,
            output: current.output,
            exitCode: nil,
            excludeFromContext: current.excluded,
            truncated: false,
            timedOut: false,
            errorMessage: "Aborted",
            startedAt: now,
            completedAt: now
        )
        nextBashSequence += 1
        let aborted = try BashExecution(wire, session: id)
        bashExecutions[executionID] = aborted
        if session.activeBashID == executionID {
            session.activeBashID = nil
        }
        if let index = session.messages.firstIndex(where: { $0.id == executionID }) {
            session.messages[index] = aborted.message
        } else {
            session.messages.append(aborted.message)
        }
        session.lastActivity = now
        await publish(session)
    }

    private static func parsedExitCode(in command: String) -> Int? {
        guard let range = command.range(of: #"exit\s+(\d+)"#, options: .regularExpression) else { return nil }
        let digits = command[range].split(whereSeparator: \.isWhitespace).last
        return digits.flatMap { Int($0) }
    }

    private static func simulatedOutput(for command: String) -> String {
        let firstPart = command.split(separator: ";").first.map(String.init) ?? command
        let trimmed = firstPart.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("echo ") {
            return String(trimmed.dropFirst(5)) + "\n"
        }
        return ""
    }
}

/// Bridges `StubServer` into `ServerStore` (`ServerNetwork`) and
/// `SessionsStore` (`SessionsNetwork`).
struct StubNetwork: ServerNetwork, SessionsNetwork {
    let server: StubServer

    func redeem(server: URL, code: String, deviceName: String) async throws -> String {
        "kit_device_stub"
    }

    func status(server: URL, token: String, name: String) async throws -> ServerStatus {
        await self.server.status()
    }

    func sessionsByAttention(on server: SavedServer) async throws -> AttentionListing {
        await self.server.attentionListing()
    }

    func activity(on server: SavedServer) async throws -> [String: SessionTabStatus] {
        await self.server.activity()
    }

    func snapshot(_ id: String, on server: SavedServer) async throws -> SessionExcerpt {
        try await self.server.snapshot(id)
    }

    func client(for server: SavedServer) -> any SessionService {
        StubClient(serverID: server.name, server: self.server)
    }
}

/// `SessionService` backed by an in-memory `StubServer`.
struct StubClient: SessionService {
    let serverID: String
    let isDemo = false
    let server: StubServer

    func sessions() async throws -> [SessionExcerpt] {
        await server.allSessions()
    }

    func snapshot(_ id: String) async throws -> SessionExcerpt {
        try await server.snapshot(id)
    }

    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {
        try await server.watch(id, receive: receive)
    }

    func history(_ id: String, before: String) async throws -> TranscriptHistoryPage {
        TranscriptHistoryPage(sessionID: id, messages: [], previousCursor: nil)
    }

    func submit(_ session: String, input: WirePromptInput) async throws -> WirePromptSubmission {
        try await server.submit(session, input: input)
    }

    func respond(_ session: String, input: WireInteractionResponse) async throws {
        try await server.respond(session, input: input)
    }

    func abort(_ session: String, turn: String) async throws {
        try await server.abort(session)
    }

    func renameSession(_ id: String, name: String) async throws -> SessionExcerpt {
        try await server.rename(id, name: name)
    }

    func deleteSession(_ id: String) async throws {
        try await server.delete(id)
    }

    func deleteSession(_ id: String, cancelTasks: Bool) async throws {
        try await server.delete(id)
    }

    func startBash(_ session: String, input: WireBashExecutionInput) async throws -> BashExecution {
        try await server.startBash(session, input: input)
    }

    func bash(_ session: String, id: String) async throws -> BashExecution {
        try await server.bash(session, executionID: id)
    }

    func abortBash(_ session: String, id: String) async throws {
        try await server.abortBash(session, executionID: id)
    }
}
#endif
