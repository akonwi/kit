import Foundation

/// Composer operations against the session host; presentation never reads its filesystem.
public protocol ModelCatalogRefreshClient: SessionClient {
    func refreshModels() async throws -> [WireModelCapability]
}

public protocol ComposerClient: SessionClient {
    func fileIndex(_ session: String, refresh: Bool) async throws -> FileIndex
    func models() async throws -> [WireModelCapability]
    func configure(_ session: String, input: WireConfigureSessionInput) async throws -> WireConfigureSessionResult
    func files(_ session: String) async throws -> [String]
    func files(_ session: String, refresh: Bool) async throws -> [String]
    func uploadVideo(_ session: String, file: URL) async throws -> WireAttachmentInfo
    func upload(_ session: String, filename: String, data: Data) async throws -> WireAttachmentInfo
    func resolveAttachments(_ session: String, ids: [String]) async throws -> WireAttachmentResolution
    func respond(_ session: String, input: WireInteractionResponse) async throws
}

extension ComposerClient {
    public func uploadVideo(_ session: String, file: URL) async throws -> WireAttachmentInfo {
        throw MutationNotSent(reason: "Update the server to attach videos.")
    }

    public func fileIndex(_ session: String, refresh: Bool) async throws -> FileIndex {
        FileIndex(paths: try await files(session, refresh: refresh))
    }
    public func files(_ session: String, refresh: Bool) async throws -> [String] { try await files(session) }
}

extension ServerClient: ModelCatalogRefreshClient {
    public func refreshModels() async throws -> [WireModelCapability] { try await resolve().refreshModels() }
}

extension ServerClient: ComposerClient {
    public func fileIndex(_ session: String, refresh: Bool) async throws -> FileIndex {
        try await resolve().fileIndex(session, refresh: refresh)
    }
    public func configure(_ session: String, input: WireConfigureSessionInput) async throws -> WireConfigureSessionResult {
        try await resolve().configure(session, input: input)
    }
    public func files(_ session: String) async throws -> [String] { try await resolve().files(session) }
    public func files(_ session: String, refresh: Bool) async throws -> [String] { try await resolve().files(session, refresh: refresh) }
    public func uploadVideo(_ session: String, file: URL) async throws -> WireAttachmentInfo {
        try await resolve().uploadVideo(session, file: file)
    }
    public func upload(_ session: String, filename: String, data: Data) async throws -> WireAttachmentInfo {
        try await resolve().upload(session, filename: filename, data: data)
    }
    public func resolveAttachments(_ session: String, ids: [String]) async throws -> WireAttachmentResolution {
        try await resolve().resolveAttachments(session, ids: ids)
    }
    public func respond(_ session: String, input: WireInteractionResponse) async throws {
        try await resolve().respond(session, input: input)
    }
}
