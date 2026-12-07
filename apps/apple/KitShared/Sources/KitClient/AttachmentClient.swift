import Foundation

/// Attachment reads are scoped to the owning session and its server.
public protocol AttachmentClient: SessionClient {
    func resolveAttachments(_ session: String, ids: [String]) async throws -> WireAttachmentResolution
    func videoContent(_ session: String, attachmentID: String, to destination: URL) async throws
    func attachmentContent(_ session: String, info: WireAttachmentInfo) async throws -> Data
}

extension AttachmentClient {
    public func videoContent(_ session: String, attachmentID: String, to destination: URL) async throws {
        throw ClientError.http(404)
    }
}

extension ServerClient: AttachmentClient {
    public func videoContent(_ session: String, attachmentID: String, to destination: URL) async throws {
        try await resolve().videoContent(session, attachmentID: attachmentID, to: destination)
    }

    public func attachmentContent(_ session: String, info: WireAttachmentInfo) async throws -> Data {
        try await resolve().attachmentContent(session, info: info)
    }
}
