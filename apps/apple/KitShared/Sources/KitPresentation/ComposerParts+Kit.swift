import Foundation
import KitClient
import KitConversationUI

extension QueuedPrompts {
    /// The follow-ups a Kit session has queued.
    public init(_ queue: FollowUpState) {
        self.init(count: queue.count, previews: queue.previews, heldReason: queue.admissionFailure)
    }
}

extension ComposerAttachmentTile {
    /// A file a Kit draft is uploading or has uploaded.
    public init(_ item: ComposerAttachments.Item) {
        self.init(id: item.id.uuidString, filename: item.filename, preview: item.preview, busy: item.busy,
                  error: item.error, canRetry: item.canRetry, isImage: item.isImage, isVideo: item.isVideo,
                  size: item.data.map { ByteCountFormatter.string(fromByteCount: Int64($0.count), countStyle: .file) })
    }
}
