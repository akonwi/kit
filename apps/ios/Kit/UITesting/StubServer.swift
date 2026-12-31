#if DEBUG
import Foundation
import KitClient
import UIKit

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
    typealias WatchHandler = @Sendable (StubServer, String) async -> Void
    typealias ScratchpadConflictHandler = @Sendable (String, String, Int64) -> String?

    struct StubDiffTarget: Sendable {
        let entry: WireDiffTargetEntry
        let observation: WireDiffObservation
        let files: [WireDiffFileSummary]
        let hunksByPath: [String: [WireDiffHunk]]
    }

    struct StubFile: Sendable {
        let data: Data
        let revision: String
        let modifiedAt: String

        init(text: String, revision: String, modifiedAt: String = "2026-01-01T00:00:00Z") {
            self.data = Data(text.utf8)
            self.revision = revision
            self.modifiedAt = modifiedAt
        }

        init(data: Data, revision: String, modifiedAt: String = "2026-01-01T00:00:00Z") {
            self.data = data
            self.revision = revision
            self.modifiedAt = modifiedAt
        }
    }

    struct StubAttachment: Sendable {
        let info: WireAttachmentInfo
        let data: Data
    }

    let serverID: String
    let kitVersion: String
    let homePath: String
    let workspaceID: String
    let availableModels: [WireModelCapability]
    let settings: ServerSettings

    private var listingNumber = 0
    private let failedListings: Set<Int>
    private var order: [String]
    private var sessionsByID: [String: SessionExcerpt]
    private var queuedBySession: [String: [WirePromptInput]] = [:]
    private var filesByPath: [String: StubFile]
    private var fileOrder: [String]
    private var annotationsBySession: [String: [FileAnnotation]] = [:]
    private var nextAnnotationID: UInt64 = 1
    private var attachmentsByID: [String: StubAttachment]
    private var subagentTranscripts: [String: [TranscriptMessage]]
    private var diffTargetsList: [StubDiffTarget]
    private var scratchpadsBySession: [String: ScratchpadRecord]
    private var watchers: [String: [UUID: @Sendable (SessionExcerpt) async -> Void]] = [:]
    private var vcsWatchers: [String: [UUID: @Sendable (WireSessionVCSStatus) async -> Void]] = [:]
    private var deletionWatchers: [UUID: @Sendable ([String]) async -> Void] = [:]
    private var nextTurn = 1
    private var nextMessage = 1
    private var nextSession = 1
    private var nextBashSequence: Int64 = 1
    private var bashExecutions: [String: BashExecution] = [:]
    private var missingFolders: Set<String>

    private var onPrompt: PromptHandler?
    private var onInteraction: InteractionHandler?
    private var onWatch: WatchHandler?
    private var onScratchpadConflict: ScratchpadConflictHandler?

    static let defaultWorkspaceID = "workspace_" + String(repeating: "a", count: 43)

    static func fileRevision(_ index: Int) -> String {
        let suffix = String(format: "%04d", index)
        return "file_" + String(repeating: "f", count: 39) + suffix
    }

    static let defaultModels: [WireModelCapability] = [
        WireModelCapability(
            id: "stub/fast",
            name: "Stub Fast",
            provider: "stub",
            api: "stub",
            contextWindow: 128_000,
            maxInputTokens: nil,
            maxOutputTokens: nil,
            thinkingLevels: [.value0, .value2, .value3],
            inputs: nil,
            available: true
        ),
        WireModelCapability(
            id: "stub/pro",
            name: "Stub Pro",
            provider: "stub",
            api: "stub",
            contextWindow: 200_000,
            maxInputTokens: nil,
            maxOutputTokens: nil,
            thinkingLevels: [.value0, .value2, .value3, .value4],
            inputs: nil,
            available: true
        ),
        WireModelCapability(
            id: "openai/gpt-5.5",
            name: "GPT-5.5",
            provider: "openai",
            api: "responses",
            contextWindow: 200_000,
            maxInputTokens: nil,
            maxOutputTokens: nil,
            thinkingLevels: [.value0, .value2, .value3, .value4],
            inputs: nil,
            available: true
        ),
    ]

    init(
        serverID: String = "studio",
        kitVersion: String = "0.80.0",
        homePath: String = "/Users/demo",
        workspaceID: String = StubServer.defaultWorkspaceID,
        models: [WireModelCapability] = StubServer.defaultModels,
        settings: ServerSettings = ServerSettings(defaultModel: "stub/fast", newSessionModel: "stub/fast"),
        missingFolders: Set<String> = ["/Users/demo/kit-ios-no-such-folder"],
        files: [(String, StubFile)] = [],
        attachments: [StubAttachment] = [],
        subagentTranscripts: [String: [TranscriptMessage]] = [:],
        diffTargets: [StubDiffTarget] = [],
        annotations: [String: [FileAnnotation]] = [:],
        scratchpads: [String: ScratchpadRecord] = [:],
        sessions: [SessionExcerpt],
        failedListings: Set<Int> = [],
        onPrompt: PromptHandler? = nil,
        onInteraction: InteractionHandler? = nil,
        onWatch: WatchHandler? = nil,
        onScratchpadConflict: ScratchpadConflictHandler? = nil
    ) {
        self.serverID = serverID
        self.kitVersion = kitVersion
        self.homePath = homePath
        self.workspaceID = workspaceID
        self.availableModels = models
        self.settings = settings
        self.failedListings = failedListings
        self.missingFolders = missingFolders
        self.fileOrder = files.map(\.0)
        self.filesByPath = Dictionary(uniqueKeysWithValues: files)
        self.attachmentsByID = Dictionary(uniqueKeysWithValues: attachments.map { ($0.info.id, $0) })
        self.subagentTranscripts = subagentTranscripts
        self.diffTargetsList = diffTargets
        self.annotationsBySession = annotations
        self.nextAnnotationID = (annotations.values.flatMap { $0 }.map(\.id).max() ?? 0) + 1
        self.scratchpadsBySession = scratchpads
        self.order = sessions.map(\.id)
        self.sessionsByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        self.onPrompt = onPrompt
        self.onInteraction = onInteraction
        self.onWatch = onWatch
        self.onScratchpadConflict = onScratchpadConflict
    }

    // MARK: Reading

    func allSessions() -> [SessionExcerpt] {
        order.compactMap { sessionsByID[$0] }
    }

    func attentionListing() throws -> AttentionListing {
        listingNumber += 1
        if failedListings.contains(listingNumber) { throw URLError(.cannotConnectToHost) }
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
        if let onWatch {
            Task { await onWatch(self, id) }
        }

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

    func watchVCS(_ id: String, receive: @escaping @Sendable (WireSessionVCSStatus) async -> Void) async throws {
        let initial = try vcs(id)
        let token = UUID()
        vcsWatchers[id, default: [:]][token] = receive
        await receive(initial)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        } onCancel: {
            Task { await self.removeVCSWatcher(id: id, token: token) }
        }
    }

    private func removeVCSWatcher(id: String, token: UUID) {
        vcsWatchers[id]?.removeValue(forKey: token)
    }

    func vcs(_ id: String) throws -> WireSessionVCSStatus {
        let cwd = (try? snapshot(id).cwd) ?? "\(homePath)/project"
        return WireSessionVCSStatus(sessionId: id, cwd: cwd, status: nil)
    }

    func watchDeletions(known: @escaping @Sendable () async -> [String],
                        deleted: @escaping @Sendable ([String]) async -> Void) async throws {
        let token = UUID()
        deletionWatchers[token] = deleted
        let currentKnown = await known()
        let alreadyGone = currentKnown.filter { sessionsByID[$0] == nil }
        if !alreadyGone.isEmpty {
            await deleted(alreadyGone)
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        } onCancel: {
            Task { await self.removeDeletionWatcher(token: token) }
        }
    }

    private func removeDeletionWatcher(token: UUID) {
        deletionWatchers.removeValue(forKey: token)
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

    // MARK: Prompt, queue & interaction flow

    func submit(_ id: String, input: WirePromptInput) async throws -> WirePromptSubmission {
        guard var session = sessionsByID[id] else { throw ClientError.missingSession }

        if session.activeRunID != nil {
            var queued = queuedBySession[id] ?? []
            queued.append(input)
            queuedBySession[id] = queued
            let wireQueue = Self.wireQueue(for: queued)
            session.followUps = try FollowUpState(wireQueue)
            await publish(session)
            return WirePromptSubmission(reservation: nil, queued: true, queue: wireQueue)
        }

        let turnID = "stub_turn_\(nextTurn)"
        nextTurn += 1

        let consumedIDs = Set(input.annotationIds ?? [])
        let attachedAnnotations: [FileAnnotation]?
        if !consumedIDs.isEmpty {
            let current = annotationsBySession[id] ?? []
            attachedAnnotations = current.filter { consumedIDs.contains($0.id) }
            let remaining = current.filter { !consumedIDs.contains($0.id) }
            annotationsBySession[id] = remaining
            session.annotations = remaining
        } else {
            attachedAnnotations = nil
        }

        let userMessage = TranscriptMessage(
            id: makeMessageID(),
            role: "user",
            text: input.text,
            tools: [],
            annotations: attachedAnnotations?.isEmpty == false ? attachedAnnotations : nil
        )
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
            queue: Self.wireQueue(for: queuedBySession[id] ?? [])
        )
    }

    func restoreFollowUps(_ id: String) async throws -> WireRestoreFollowUpsResult {
        guard var session = sessionsByID[id] else { throw ClientError.missingSession }
        let restored = queuedBySession.removeValue(forKey: id) ?? []
        let empty = WireFollowUpQueue(count: 0, previews: nil, annotationIds: nil)
        session.followUps = try FollowUpState(empty)
        await publish(session)
        return WireRestoreFollowUpsResult(
            messages: restored,
            queue: empty
        )
    }

    func promoteFollowUps(_ id: String) async throws -> WirePromoteFollowUpsResult {
        let count = queuedBySession[id]?.count ?? 0
        return WirePromoteFollowUpsResult(promoted: count, queue: Self.wireQueue(for: queuedBySession[id] ?? []))
    }

    private static func wireQueue(for queued: [WirePromptInput]) -> WireFollowUpQueue {
        let previews = queued.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return WireFollowUpQueue(count: queued.count, previews: previews.isEmpty ? nil : previews, annotationIds: nil)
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
        queuedBySession.removeValue(forKey: id)
        let listeners = Array(deletionWatchers.values)
        for notify in listeners {
            await notify([id])
        }
    }

    // MARK: Configuration, lifecycle & workspace

    func configure(_ id: String, input: WireConfigureSessionInput) async throws -> WireConfigureSessionResult {
        guard var session = sessionsByID[id] else { throw ClientError.missingSession }
        let revision = (session.configurationRevision ?? 0) + 1
        session.model = input.model
        if let thinking = input.thinkingLevel?.rawValue {
            session.thinking = thinking
        }
        session.configurationRevision = revision
        let now = ISO8601DateFormatter().string(from: Date())
        session.lastActivity = now
        await publish(session)

        let info = Components.Schemas.SessionInfo(
            activity: nil,
            configurationRevision: Int(revision),
            createdAt: session.date,
            cwd: session.cwd ?? "\(homePath)/project",
            id: session.id,
            inputs: session.inputs,
            model: session.model,
            name: session.title,
            parentSessionId: session.parentSessionID,
            parentSessionName: session.parentSessionName,
            temporary: session.isTemporary,
            thinkingLevel: session.thinking,
            updatedAt: now
        )
        return WireConfigureSessionResult(eventStreamId: "stub_cfg_\(revision)", session: info)
    }

    func fork(_ id: String, input: WireForkSessionInput) async throws -> ForkedSession {
        guard let parent = sessionsByID[id] else { throw ClientError.missingSession }
        let childID = "sess_fork_\(nextSession)"
        nextSession += 1
        let now = ISO8601DateFormatter().string(from: Date())
        let title = input.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let child = SessionExcerpt(
            id: childID,
            title: (title?.isEmpty == false ? title! : "\(parent.title) fork"),
            parentSessionID: parent.id,
            parentSessionName: parent.title,
            sourceTitle: parent.sourceTitle,
            model: parent.model,
            thinking: parent.thinking,
            workspace: parent.workspace,
            cwd: parent.cwd,
            date: now,
            lastActivity: now,
            messages: parent.messages,
            promptCommands: parent.promptCommands,
            configurationRevision: 1
        )
        await publish(child)
        return ForkedSession(session: child, firstTurnError: nil)
    }

    func createSession(_ input: WireCreateSessionInput) async throws -> SessionExcerpt {
        let resolvedCWD = Self.expandHome(input.cwd, home: homePath)
        if missingFolders.contains(resolvedCWD) || input.cwd.contains("no-such-folder") {
            throw ClientError.http(400)
        }
        let id = (input.id?.isEmpty == false) ? input.id! : "sess_created_\(nextSession)"
        nextSession += 1
        let now = ISO8601DateFormatter().string(from: Date())
        let folderName = URL(fileURLWithPath: resolvedCWD).lastPathComponent
        let title = input.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let session = SessionExcerpt(
            id: id,
            isTemporary: input.temporary,
            title: (title?.isEmpty == false ? title! : folderName),
            sourceTitle: "Kit server",
            model: input.model,
            thinking: input.thinkingLevel ?? "off",
            workspace: folderName,
            cwd: resolvedCWD,
            date: now,
            lastActivity: now,
            messages: [],
            configurationRevision: 1
        )
        await publish(session)
        return session
    }

    func reload(_ id: String) async throws -> WireReloadSessionResult {
        guard let session = sessionsByID[id] else { throw ClientError.missingSession }
        return WireReloadSessionResult(sessionId: session.id, eventStreamId: "stub_reload_\(nextTurn)",
                                       sources: nil, diagnostics: nil, warnings: nil)
    }

    func changeDirectory(_ id: String, input: WireChangeCWDInput) async throws -> SessionExcerpt {
        guard var session = sessionsByID[id] else { throw ClientError.missingSession }
        let base = session.cwd ?? "\(homePath)/project"
        let resolved: String
        if input.path.hasPrefix("/") {
            resolved = URL(fileURLWithPath: input.path).standardizedFileURL.path
        } else if input.path.hasPrefix("~") {
            resolved = URL(fileURLWithPath: Self.expandHome(input.path, home: homePath)).standardizedFileURL.path
        } else {
            resolved = URL(fileURLWithPath: base).appendingPathComponent(input.path).standardizedFileURL.path
        }
        session.cwd = resolved
        session.workspace = URL(fileURLWithPath: resolved).lastPathComponent
        session.lastActivity = ISO8601DateFormatter().string(from: Date())
        await publish(session)

        let vcsStatus = WireSessionVCSStatus(sessionId: id, cwd: resolved, status: nil)
        let listeners = Array((vcsWatchers[id] ?? [:]).values)
        for deliver in listeners {
            await deliver(vcsStatus)
        }
        return session
    }

    private static func expandHome(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + String(path.dropFirst()) }
        return path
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

    // MARK: Workspace files & downloads

    func fileIndex(_ id: String) throws -> FileIndex {
        let cwd = (try? snapshot(id).cwd) ?? "\(homePath)/project"
        return FileIndex(paths: fileOrder, cwd: cwd, truncated: false)
    }

    func workspace(_ id: String) throws -> WireWorkspaceRef {
        let cwd = (try? snapshot(id).cwd) ?? "\(homePath)/project"
        let limits = Components.Schemas.WorkspaceLimits(
            defaultDirectoryPageSize: 200,
            maxActiveRequests: 8,
            maxDirectoryEntries: 10_000,
            maxDirectoryObservationBytes: 2_000_000,
            maxDirectoryPageSize: 500,
            maxDirectoryResponseBytes: 2_000_000,
            maxPathBytes: 4096,
            maxPathComponents: 128,
            maxPendingRequests: 64,
            maxPreviewBytes: 1_048_576,
            maxPreviewLines: 10_000
        )
        return WireWorkspaceRef(cwd: cwd, limits: limits, sessionId: id, state: "ready", workspaceId: workspaceID)
    }

    func checkFile(_ id: String, target: FileDownloadTarget) throws -> FileDownloadInfo {
        let (path, workspace, file) = try lookupFile(target)
        return FileDownloadInfo(
            session: id,
            workspace: workspace,
            path: path,
            revision: file.data.isEmpty ? nil : file.revision,
            size: Int64(file.data.count),
            modifiedAt: file.modifiedAt
        )
    }

    func downloadFile(
        _ id: String,
        target: FileDownloadTarget,
        cachedRevision: String?,
        maxBytes: Int64?,
        to destination: URL,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) throws -> FileDownloadResult {
        let (path, workspace, file) = try lookupFile(target)
        let info = FileDownloadInfo(
            session: id,
            workspace: workspace,
            path: path,
            revision: file.data.isEmpty ? nil : file.revision,
            size: Int64(file.data.count),
            modifiedAt: file.modifiedAt
        )
        if let cachedRevision, let revision = info.revision, cachedRevision == revision {
            return FileDownloadResult(info: info, notModified: true, bytes: 0, truncated: false)
        }
        let total = Int64(file.data.count)
        let limit = maxBytes.map { Int(min(total, $0)) } ?? file.data.count
        let slice = file.data.prefix(limit)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(slice).write(to: destination, options: .atomic)
        progress?(Int64(slice.count), total)
        return FileDownloadResult(info: info, notModified: false, bytes: Int64(slice.count), truncated: slice.count < file.data.count)
    }

    private func lookupFile(_ target: FileDownloadTarget) throws -> (String, String?, StubFile) {
        switch target {
        case .workspace(let ws, let path):
            guard let file = filesByPath[path] else { throw FileDownloadError.response(404) }
            return (path, ws, file)
        case .host(let path):
            guard let file = filesByPath[path] else { throw FileDownloadError.response(404) }
            return (path, nil, file)
        }
    }

    // MARK: Annotations

    func annotations(_ id: String) -> [FileAnnotation] {
        annotationsBySession[id] ?? []
    }

    func createAnnotation(_ id: String, input: WireCreateAnnotationInput) async throws -> FileAnnotation {
        let noteID = nextAnnotationID
        nextAnnotationID += 1
        let note = try FileAnnotation(
            id: noteID,
            anchor: input.anchor,
            body: input.body,
            source: "client",
            stale: false,
            complete: true
        )
        annotationsBySession[id, default: []].append(note)
        await syncAnnotations(id)
        return note
    }

    func updateAnnotation(_ id: String, input: WireUpdateAnnotationInput) async throws -> FileAnnotation {
        guard var list = annotationsBySession[id],
              let index = list.firstIndex(where: { $0.id == input.annotationId }) else {
            throw ClientError.http(404)
        }
        let existing = list[index]
        let updated = try FileAnnotation(
            id: existing.id,
            anchor: existing.anchor,
            body: input.body,
            source: existing.source,
            stale: existing.stale,
            complete: true,
            truncated: existing.truncated,
            diffTarget: existing.diffTarget,
            validationDeferred: existing.validationDeferred
        )
        list[index] = updated
        annotationsBySession[id] = list
        await syncAnnotations(id)
        return updated
    }

    func deleteAnnotation(_ id: String, annotationID: UInt64) async throws {
        annotationsBySession[id]?.removeAll { $0.id == annotationID }
        await syncAnnotations(id)
    }

    private func syncAnnotations(_ id: String) async {
        guard var session = sessionsByID[id] else { return }
        session.annotations = annotationsBySession[id] ?? []
        await publish(session)
    }

    // MARK: Attachments

    func resolveAttachments(_ ids: [String]) -> WireAttachmentResolution {
        var found: [WireAttachmentInfo] = []
        var missing: [String] = []
        for id in ids {
            if let item = attachmentsByID[id] {
                found.append(item.info)
            } else {
                missing.append(id)
            }
        }
        return WireAttachmentResolution(attachments: found, missingAttachmentIds: missing.isEmpty ? nil : missing)
    }

    func attachmentContent(_ info: WireAttachmentInfo) throws -> Data {
        guard let item = attachmentsByID[info.id] else { throw ClientError.http(404) }
        return item.data
    }

    // MARK: Subagents

    func subagentTranscript(conversation: String) -> [TranscriptMessage] {
        subagentTranscripts[conversation] ?? []
    }

    func dismissSubagent(_ id: String, conversation: String) async throws {
        guard var session = sessionsByID[id], let roster = session.subagents else { return }
        let remaining = roster.items.filter { $0.conversationID != conversation }
        session.subagents = SubagentRoster(items: remaining, diagnostics: roster.diagnostics)
        await publish(session)
    }

    // MARK: Diff

    func diffTargets(_ id: String) -> WireDiffTargetCatalog {
        WireDiffTargetCatalog(sessionId: id, workspaceId: workspaceID, targets: diffTargetsList.map(\.entry), diagnostics: nil)
    }

    func observeDiff(_ id: String, input: WireObserveDiffInput) throws -> WireWorkingTreePage {
        guard let target = diffTargetsList.first(where: {
            $0.entry.targetId == input.expectedTargetId || $0.entry.reference == input.targetReference
        }) ?? diffTargetsList.first else {
            throw ClientError.http(404)
        }
        return WireWorkingTreePage(observation: target.observation, files: target.files, nextCursor: nil)
    }

    func readDiff(_ id: String, input: WireReadFileDiffInput) throws -> WireFileDiffPage {
        guard let target = diffTargetsList.first(where: { $0.entry.targetId == input.targetId }) ?? diffTargetsList.first,
              let file = target.files.first(where: { $0.path == input.path }) else {
            throw ClientError.http(404)
        }
        return WireFileDiffPage(
            observation: target.observation,
            file: file,
            computation: WireDiffComputation(state: "complete", reason: nil),
            hunks: target.hunksByPath[input.path] ?? [],
            nextCursor: nil
        )
    }

    // MARK: Scratchpad

    func scratchpad(_ id: String) -> ScratchpadRecord {
        if let existing = scratchpadsBySession[id] { return existing }
        let record = ScratchpadRecord(owner: id, content: "", revision: 1, updatedAt: "2026-01-01T00:00:00Z")
        scratchpadsBySession[id] = record
        return record
    }

    func updateScratchpad(_ id: String, content: String, expectedRevision: Int64) async throws -> ScratchpadRecord {
        let current = scratchpad(id)
        let now = ISO8601DateFormatter().string(from: Date())
        if expectedRevision != current.revision {
            throw ScratchpadFailure.conflict(current)
        }
        if let injected = onScratchpadConflict?(id, content, expectedRevision) {
            let conflicted = ScratchpadRecord(owner: current.owner, content: injected,
                                              revision: current.revision + 1, updatedAt: now)
            scratchpadsBySession[id] = conflicted
            await update(id) { $0.scratchpad = conflicted }
            throw ScratchpadFailure.conflict(conflicted)
        }
        let updated = ScratchpadRecord(owner: current.owner, content: content,
                                       revision: current.revision + 1, updatedAt: now)
        scratchpadsBySession[id] = updated
        await update(id) { $0.scratchpad = updated }
        return updated
    }
}

/// Bridges `StubServer` into `ServerStore` (`ServerNetwork`) and
/// `SessionsStore` (`SessionsNetwork`).
struct StubNetwork: ServerNetwork, SessionsNetwork {
    let server: StubServer
    var additionalServers: [String: StubServer] = [:]

    private func stub(_ name: String) -> StubServer { additionalServers[name] ?? server }

    func redeem(server: URL, code: String, deviceName: String) async throws -> String {
        "kit_device_stub"
    }

    func status(server: URL, token: String, name: String) async throws -> ServerStatus {
        await stub(name).status()
    }

    func sessionsByAttention(on server: SavedServer) async throws -> AttentionListing {
        try await stub(server.name).attentionListing()
    }

    func activity(on server: SavedServer) async throws -> [String: SessionTabStatus] {
        await stub(server.name).activity()
    }

    func snapshot(_ id: String, on server: SavedServer) async throws -> SessionExcerpt {
        try await stub(server.name).snapshot(id)
    }

    func client(for server: SavedServer) -> any SessionService {
        StubClient(serverID: server.name, server: stub(server.name))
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

    func restoreFollowUps(_ session: String) async throws -> WireRestoreFollowUpsResult {
        try await server.restoreFollowUps(session)
    }

    func promoteFollowUps(_ session: String) async throws -> WirePromoteFollowUpsResult {
        try await server.promoteFollowUps(session)
    }

    func models() async throws -> [WireModelCapability] {
        server.availableModels
    }

    func configure(_ session: String, input: WireConfigureSessionInput) async throws -> WireConfigureSessionResult {
        try await server.configure(session, input: input)
    }

    func forkSession(_ id: String, input: WireForkSessionInput) async throws -> ForkedSession {
        try await server.fork(id, input: input)
    }

    func reloadSession(_ id: String) async throws -> WireReloadSessionResult {
        try await server.reload(id)
    }

    func changeDirectory(_ session: String, input: WireChangeCWDInput) async throws -> SessionExcerpt {
        try await server.changeDirectory(session, input: input)
    }

    func serverSettings() async throws -> ServerSettings {
        server.settings
    }

    func home() async throws -> String {
        server.homePath
    }

    func createSession(_ input: WireCreateSessionInput) async throws -> SessionExcerpt {
        try await server.createSession(input)
    }

    func vcs(_ session: String) async throws -> WireSessionVCSStatus {
        try await server.vcs(session)
    }

    func watchVCS(_ session: String, receive: @escaping @Sendable (WireSessionVCSStatus) async -> Void) async throws {
        try await server.watchVCS(session, receive: receive)
    }

    func watchSessionDeletions(known: @escaping @Sendable () async -> [String],
                               deleted: @escaping @Sendable ([String]) async -> Void) async throws {
        try await server.watchDeletions(known: known, deleted: deleted)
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

    func fileIndex(_ session: String, refresh: Bool) async throws -> FileIndex {
        try await server.fileIndex(session)
    }

    func files(_ session: String) async throws -> [String] {
        try await server.fileIndex(session).paths
    }

    func files(_ session: String, refresh: Bool) async throws -> [String] {
        try await server.fileIndex(session).paths
    }

    func workspace(_ session: String) async throws -> WireWorkspaceRef {
        try await server.workspace(session)
    }

    func checkFile(_ session: String, target: FileDownloadTarget) async throws -> FileDownloadInfo {
        try await server.checkFile(session, target: target)
    }

    func downloadFile(_ session: String, target: FileDownloadTarget, cachedRevision: String?, maxBytes: Int64?,
                      to destination: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> FileDownloadResult {
        try await server.downloadFile(session, target: target, cachedRevision: cachedRevision, maxBytes: maxBytes,
                                      to: destination, progress: progress)
    }

    func annotations(_ session: String) async throws -> [FileAnnotation] {
        await server.annotations(session)
    }

    func createAnnotation(_ session: String, input: WireCreateAnnotationInput) async throws -> FileAnnotation {
        try await server.createAnnotation(session, input: input)
    }

    func updateAnnotation(_ session: String, input: WireUpdateAnnotationInput) async throws -> FileAnnotation {
        try await server.updateAnnotation(session, input: input)
    }

    func deleteAnnotation(_ session: String, id: UInt64) async throws {
        try await server.deleteAnnotation(session, annotationID: id)
    }

    func resolveAttachments(_ session: String, ids: [String]) async throws -> WireAttachmentResolution {
        await server.resolveAttachments(ids)
    }

    func attachmentContent(_ session: String, info: WireAttachmentInfo) async throws -> Data {
        try await server.attachmentContent(info)
    }

    func subagentTranscript(session: String, conversation: String) async throws -> [TranscriptMessage] {
        await server.subagentTranscript(conversation: conversation)
    }

    func dismissSubagent(_ session: String, conversation: String, generation: UInt64) async throws {
        try await server.dismissSubagent(session, conversation: conversation)
    }

    func diffTargets(_ session: String) async throws -> WireDiffTargetCatalog {
        await server.diffTargets(session)
    }

    func observeDiff(_ session: String, input: WireObserveDiffInput) async throws -> WireWorkingTreePage {
        try await server.observeDiff(session, input: input)
    }

    func readDiff(_ session: String, input: WireReadFileDiffInput) async throws -> WireFileDiffPage {
        try await server.readDiff(session, input: input)
    }

    func scratchpad(session: String) async throws -> ScratchpadRecord {
        await server.scratchpad(session)
    }

    func updateScratchpad(session: String, content: String, expectedRevision: Int64) async throws -> ScratchpadRecord {
        try await server.updateScratchpad(session, content: content, expectedRevision: expectedRevision)
    }
}
#endif
