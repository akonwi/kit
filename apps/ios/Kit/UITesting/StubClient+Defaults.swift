#if DEBUG
import Foundation
import KitClient

/// Default conformances for `StubClient` covering `SessionService` endpoints
/// that a scenario does not need to customize. Read-only queries return empty
/// defaults and long-lived watches stay open until cancelled; unimplemented
/// mutations throw `StubError.unimplemented`.
extension StubClient {
    // MARK: Composer & models

    func models() async throws -> [WireModelCapability] {
        [
            WireModelCapability(
                id: "stub/model",
                name: "Stub Model",
                provider: "stub",
                api: "stub",
                contextWindow: 128_000,
                maxInputTokens: nil,
                maxOutputTokens: nil,
                thinkingLevels: nil,
                inputs: nil,
                available: true
            ),
        ]
    }

    func configure(_ session: String, input: WireConfigureSessionInput) async throws -> WireConfigureSessionResult {
        throw StubError.unimplemented("configure")
    }

    func fileIndex(_ session: String, refresh: Bool) async throws -> FileIndex {
        FileIndex(paths: [])
    }

    func files(_ session: String) async throws -> [String] { [] }
    func files(_ session: String, refresh: Bool) async throws -> [String] { [] }

    func uploadVideo(_ session: String, file: URL) async throws -> WireAttachmentInfo {
        throw StubError.unimplemented("uploadVideo")
    }

    func upload(_ session: String, filename: String, data: Data) async throws -> WireAttachmentInfo {
        throw StubError.unimplemented("upload")
    }

    func resolveAttachments(_ session: String, ids: [String]) async throws -> WireAttachmentResolution {
        WireAttachmentResolution(attachments: [], missingAttachmentIds: ids)
    }

    // MARK: Session mutations & commands

    func restoreFollowUps(_ session: String) async throws -> WireRestoreFollowUpsResult {
        WireRestoreFollowUpsResult(messages: [], queue: WireFollowUpQueue(count: 0, previews: nil, annotationIds: nil))
    }

    func promoteFollowUps(_ session: String) async throws -> WirePromoteFollowUpsResult {
        WirePromoteFollowUpsResult(promoted: 0, queue: WireFollowUpQueue(count: 0, previews: nil, annotationIds: nil))
    }

    func submitPromptCommand(_ id: String, input: WirePromptCommandInput) async throws -> WirePromptSubmission {
        throw StubError.unimplemented("submitPromptCommand")
    }

    func executePluginCommand(_ session: String, input: WirePluginCommandInput) async throws {
        throw StubError.unimplemented("executePluginCommand")
    }

    func compactSession(_ id: String, input: WireCompactSessionInput) async throws -> WireCompactSessionResult {
        throw StubError.unimplemented("compactSession")
    }

    func forkSession(_ id: String, input: WireForkSessionInput) async throws -> ForkedSession {
        throw StubError.unimplemented("forkSession")
    }

    func disposeSession(_ id: String) async throws {
        try await deleteSession(id)
    }

    func reloadSession(_ id: String) async throws -> WireReloadSessionResult {
        throw StubError.unimplemented("reloadSession")
    }

    func changeDirectory(_ session: String, input: WireChangeCWDInput) async throws -> SessionExcerpt {
        throw StubError.unimplemented("changeDirectory")
    }

    // MARK: Annotations

    func annotations(_ session: String) async throws -> [FileAnnotation] { [] }

    func createAnnotation(_ session: String, input: WireCreateAnnotationInput) async throws -> FileAnnotation {
        throw StubError.unimplemented("createAnnotation")
    }

    func updateAnnotation(_ session: String, input: WireUpdateAnnotationInput) async throws -> FileAnnotation {
        throw StubError.unimplemented("updateAnnotation")
    }

    func deleteAnnotation(_ session: String, id: UInt64) async throws {
        throw StubError.unimplemented("deleteAnnotation")
    }

    // MARK: Subagents

    func subagentTranscript(session: String, conversation: String) async throws -> [TranscriptMessage] { [] }

    func configureSubagent(_ session: String, conversation: String, generation: UInt64,
                           model: String?, thinking: String?) async throws -> SubagentConfigurationResult {
        throw StubError.unimplemented("configureSubagent")
    }

    func dismissSubagent(_ session: String, conversation: String, generation: UInt64) async throws {
        throw StubError.unimplemented("dismissSubagent")
    }

    // MARK: VCS, pull requests & deletions watch

    func vcs(_ session: String) async throws -> WireSessionVCSStatus {
        let cwd = (try? await snapshot(session).cwd) ?? "/Users/demo/project"
        return WireSessionVCSStatus(sessionId: session, cwd: cwd, status: nil)
    }

    func watchVCS(_ session: String, receive: @escaping @Sendable (WireSessionVCSStatus) async -> Void) async throws {
        await receive(try await vcs(session))
        try await holdUntilCancelled()
    }

    func watchPullRequest(_ session: String, receive: @escaping @Sendable (SessionPullRequestUpdate) async -> Void) async throws {
        throw PullRequestStreamNotServed()
    }

    func watchSessionDeletions(known: @escaping @Sendable () async -> [String],
                               deleted: @escaping @Sendable ([String]) async -> Void) async throws {
        try await holdUntilCancelled()
    }

    // MARK: Scratchpad

    func scratchpad(session: String) async throws -> ScratchpadRecord {
        ScratchpadRecord(owner: session, content: "", revision: 1, updatedAt: "2026-01-01T00:00:00Z")
    }

    func updateScratchpad(session: String, content: String, expectedRevision: Int64) async throws -> ScratchpadRecord {
        ScratchpadRecord(owner: session, content: content, revision: expectedRevision + 1, updatedAt: "2026-01-01T00:00:00Z")
    }

    // MARK: Diff

    func diffTargets(_ session: String) async throws -> WireDiffTargetCatalog {
        WireDiffTargetCatalog(sessionId: session, workspaceId: "ws_stub", targets: [], diagnostics: nil)
    }

    func observeDiff(_ session: String, input: WireObserveDiffInput) async throws -> WireWorkingTreePage {
        throw StubError.unimplemented("observeDiff")
    }

    func readDiff(_ session: String, input: WireReadFileDiffInput) async throws -> WireFileDiffPage {
        throw StubError.unimplemented("readDiff")
    }

    // MARK: Files & attachments

    func downloadFile(_ session: String, target: FileDownloadTarget, cachedRevision: String?, maxBytes: Int64?,
                      to destination: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> FileDownloadResult {
        throw StubError.unimplemented("downloadFile")
    }

    func checkFile(_ session: String, target: FileDownloadTarget) async throws -> FileDownloadInfo {
        throw StubError.unimplemented("checkFile")
    }

    func workspace(_ session: String) async throws -> WireWorkspaceRef {
        throw StubError.unimplemented("workspace")
    }

    func videoContent(_ session: String, attachmentID: String, to destination: URL) async throws {
        throw StubError.unimplemented("videoContent")
    }

    func attachmentContent(_ session: String, info: WireAttachmentInfo) async throws -> Data {
        throw StubError.unimplemented("attachmentContent")
    }

    // MARK: Background tasks & bash

    func backgroundTasks(session: String, running: Bool, limit: Int) async throws -> [BackgroundTaskRecord] { [] }

    func backgroundTaskPage(session: String, listing: BackgroundTaskListing, limit: Int,
                            cursor: String?) async throws -> BackgroundTaskPage {
        BackgroundTaskPage(tasks: [], nextCursor: nil)
    }

    func cancelBackgroundTask(session: String, id: String) async throws -> BackgroundTaskRecord {
        throw StubError.unimplemented("cancelBackgroundTask")
    }

    func readBackgroundTaskLog(session: String, id: String, offset: Int64) async throws -> BackgroundTaskLogChunk {
        throw StubError.unimplemented("readBackgroundTaskLog")
    }

    func startBash(_ session: String, input: WireBashExecutionInput) async throws -> BashExecution {
        throw StubError.unimplemented("startBash")
    }

    func bash(_ session: String, id: String) async throws -> BashExecution {
        throw StubError.unimplemented("bash")
    }

    func abortBash(_ session: String, id: String) async throws {
        throw StubError.unimplemented("abortBash")
    }

    // MARK: New session creation

    func serverSettings() async throws -> ServerSettings {
        throw StubError.unimplemented("serverSettings")
    }

    func home() async throws -> String { "/Users/demo" }

    func createSession(_ input: WireCreateSessionInput) async throws -> SessionExcerpt {
        throw StubError.unimplemented("createSession")
    }

    // MARK: Stream helper

    private func holdUntilCancelled() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: .seconds(3600))
        }
    }
}
#endif
