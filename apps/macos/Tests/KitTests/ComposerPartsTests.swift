import CoreGraphics
import Foundation
import KitClient
import KitConversationUI
import KitPresentation
import SwiftUI
import Testing
@testable import Kit

/// What the composer's shared parts do on the Mac: when Send now can act,
/// what Send or Stop does and says, and when an upload offers Retry.
@MainActor
struct ComposerPartsTests {
    @Test func aQueueShowsWhatKitQueuedAndWhyItIsHeld() throws {
        let held = try FollowUpState(WireFollowUpQueue(count: 4, previews: ["One", "Two"], annotationIds: nil,
                                                       admissionFailure: WireFollowUpAdmissionFailure(message: "attachment is unavailable")))
        #expect(QueuedPrompts(held) == QueuedPrompts(count: 4, previews: ["One", "Two"], heldReason: "attachment is unavailable"))
        let waiting = try FollowUpState(WireFollowUpQueue(count: 1, previews: ["One"], annotationIds: nil))
        #expect(QueuedPrompts(waiting) == QueuedPrompts(count: 1, previews: ["One"]))
    }

    @Test func sendNowNeedsARunningTurnAndAnEnabledTray() {
        let queue = QueuedPrompts(count: 2, previews: ["One", "Two"])
        #expect(QueuedPromptsTray.canSendNow(queue, enabled: true, running: true))
        #expect(!QueuedPromptsTray.canSendNow(queue, enabled: true, running: false))
        #expect(!QueuedPromptsTray.canSendNow(queue, enabled: false, running: true))
        // The Mac leaves a held queue's Send now to the server, as it did.
        let held = QueuedPrompts(count: 2, previews: ["One", "Two"], heldReason: "attachment is unavailable")
        #expect(QueuedPromptsTray.canSendNow(held, enabled: true, running: true))
    }

    @Test func theMainButtonStopsWhatRunsAndSaysWhat() {
        #expect(ComposerView.primaryAction(stoppable: false, disabled: false) == .send(enabled: true))
        #expect(ComposerView.primaryAction(stoppable: false, disabled: true) == .send(enabled: false))
        #expect(ComposerView.primaryAction(stoppable: true, disabled: false) == .stop(enabled: true))
        #expect(ComposerView.primaryAction(stoppable: true, disabled: true) == .stop(enabled: false))

        #expect(ComposerView.primaryLabel(shell: true, running: true, replaying: false) == "Stop shell command")
        #expect(ComposerView.primaryLabel(shell: false, running: true, replaying: false) == "Stop run")
        #expect(ComposerView.primaryLabel(shell: false, running: false, replaying: true) == "Stop")
        #expect(ComposerView.primaryLabel(shell: false, running: false, replaying: false) == "Send")
        #expect(ComposerView.primaryHelp(shell: true, running: false, replaying: false) == "Stop shell command")
        #expect(ComposerView.primaryHelp(shell: false, running: true, replaying: false) == "Stop response")
        #expect(ComposerView.primaryHelp(shell: false, running: false, replaying: true) == "Stop response")
        #expect(ComposerView.primaryHelp(shell: false, running: false, replaying: false) == "Send message")

        #expect(ComposerAction.waiting.enabled)
        #expect(!ComposerAction.stop(enabled: false).enabled)
    }

    @Test func aFailedUploadOffersRetryOnlyWhenItCanBeSentAgain() {
        let id = UUID()
        var kept = ComposerAttachments.Item(id: id, filename: "notes.txt", data: Data(count: 2048), busy: false)
        kept.error = "The server refused it."
        let retryable = ComposerAttachmentTile(kept)
        #expect(retryable.id == id.uuidString)
        #expect(retryable.canRetry)
        #expect(retryable.offersRetry)
        #expect(retryable.size == ByteCountFormatter.string(fromByteCount: 2048, countStyle: .file))

        var lost = ComposerAttachments.Item(id: UUID(), filename: "notes.txt", busy: false)
        lost.error = "The server refused it."
        #expect(!ComposerAttachmentTile(lost).offersRetry)

        let uploading = ComposerAttachmentTile(ComposerAttachments.Item(id: UUID(), filename: "notes.txt", data: Data(count: 2)))
        #expect(uploading.busy)
        #expect(!uploading.offersRetry)
    }

    @Test func aChipsCrossSaysWhatItRemoves() {
        #expect(ComposerChip<EmptyView>.removeLabel(for: "Annotation on a.go:3: Fix it") == "Remove Annotation on a.go:3: Fix it")
    }
}
