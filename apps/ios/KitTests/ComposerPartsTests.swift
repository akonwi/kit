import CoreGraphics
import Foundation
import KitClient
import KitConversationUI
import KitPresentation
import Testing
@testable import Kit

/// What the composer's shared parts do on iOS: when Send now can act, what
/// an attachment says and when it offers Retry, and what Send or Stop says.
@MainActor
struct ComposerPartsTests {
    @Test func aHeldQueueCannotBeSentNow() {
        let queue = QueuedPrompts(count: 2, previews: ["One", "Two"])
        #expect(QueuedPromptsTray.canSendNow(queue, enabled: true, running: true))
        #expect(!QueuedPromptsTray.canSendNow(queue, enabled: true, running: false))
        #expect(!QueuedPromptsTray.canSendNow(queue, enabled: false, running: true))
        let held = QueuedPrompts(count: 2, previews: ["One", "Two"], heldReason: "attachment is unavailable")
        #expect(!QueuedPromptsTray.canSendNow(held, enabled: true, running: true))
        #expect(QueuedPromptsTray.title(held) == "2 held")
        #expect(QueuedPromptsTray.failure(held) == "Couldn’t start: attachment is unavailable")
    }

    @Test func aFileSaysHowItsUploadIsGoing() {
        var file = ComposerAttachmentTile(id: "a", filename: "notes.txt", busy: true)
        #expect(file.detail == .uploading)
        file.busy = false
        file.size = "2 KB"
        #expect(file.detail == .text("2 KB"))
        file.error = "The server refused it."
        #expect(file.detail == .text("The server refused it."))
        #expect(!file.offersRetry)
        file.canRetry = true
        #expect(file.detail == .failed)
        #expect(file.offersRetry)

        let video = ComposerAttachmentTile(id: "v", filename: "demo.mov", isVideo: true)
        #expect(video.detail == .text("Not sent to the model"))
        let restored = ComposerAttachmentTile(id: "r", filename: "Attachment", busy: true, note: "Attached before")
        #expect(restored.detail == .text("Attached before"))
    }

    @Test func aFailedImageAlwaysOffersRetry() throws {
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        var tile = ComposerAttachmentTile(id: "i", filename: "shot.png", preview: image, isImage: true)
        #expect(!tile.offersRetry)
        #expect(tile.accessibilityLabel == "shot.png")
        tile.error = "The server refused it."
        #expect(tile.offersRetry)
        #expect(tile.accessibilityLabel == "shot.png, didn’t upload")
    }

    @Test func kitUploadsBecomeTiles() {
        let id = UUID()
        var item = ComposerAttachments.Item(id: id, filename: "notes.txt", data: Data(count: 2048), busy: false)
        item.error = "The server refused it."
        let tile = ComposerAttachmentTile(item)
        #expect(tile.id == id.uuidString)
        #expect(tile.filename == "notes.txt")
        #expect(tile.canRetry)
        #expect(tile.detail == .failed)
        #expect(tile.size == ByteCountFormatter.string(fromByteCount: 2048, countStyle: .file))
        #expect(ComposerAttachmentTile(ComposerAttachments.Item(id: UUID(), filename: "a.txt", busy: false)).detail == .text(""))
    }

    @Test func theMainButtonSaysWhatItDoes() {
        #expect(ComposerAction.send(enabled: true).label == "Send")
        #expect(ComposerAction.stop(enabled: true).label == "Stop")
        #expect(ComposerAction.waiting.label == "Waiting for the server")
        #expect(ComposerAction.waiting.enabled)
        #expect(!ComposerAction.send(enabled: false).enabled)
        #expect(ComposerMain.resolve(dictating: false, micInSendSlot: false, action: .stop(enabled: true)) == .action(.stop(enabled: true)))
    }
}
