import AppKit
import Foundation
import KitConversationUI
import KitPresentation
import SwiftUI
import Testing
@testable import Kit

private actor ComposerMock: ComposerClient {
    nonisolated let serverID = "test"
    nonisolated let isDemo = false
    var uploads = 0
    var failUpload = true
    var modelsError: (any Error)?
    func failModels(_ error: any Error) { modelsError = error }
    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.disconnected }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
    func models() async throws -> [WireModelCapability] {
        if let modelsError { throw modelsError }
        return []
    }
    func files(_ session: String) async throws -> [String] { ["README.md"] }
    func configure(_ session: String, input: WireConfigureSessionInput) async throws -> WireConfigureSessionResult { throw ClientError.http(409) }
    func respond(_ session: String, input: WireInteractionResponse) async throws {}
    func resolveAttachments(_ session: String, ids: [String]) async throws -> WireAttachmentResolution { .init(attachments: [], missingAttachmentIds: ids) }
    func upload(_ session: String, filename: String, data: Data) async throws -> WireAttachmentInfo {
        uploads += 1
        if failUpload { failUpload = false; throw ClientError.http(503) }
        try await Task.sleep(for: .milliseconds(30))
        return .init(id: "attachment_\(uploads)", sessionId: session, filename: filename, mediaType: "text/plain",
            size: Int64(data.count), sha256: String(repeating: "a", count: 64), createdAt: "", width: nil, height: nil)
    }
}

@MainActor struct ComposerClientTests {
    private func wait(_ condition: @MainActor () -> Bool) async throws {
        try await eventually { condition() }
        #expect(condition())
    }
    @Test func attachmentsRetainIdentityAndBytesAcrossFailureRetryAndSessionSwitch() async throws {
        let client = ComposerMock(), ui = SessionUIState(demo: false)
        let first = SessionIdentity(server: "test", session: "first"), second = SessionIdentity(server: "test", session: "second")
        let uploads = ui.uploads
        uploads.add(filename: "note.txt", data: Data("hello".utf8), client: client, session: "first")
        try await wait { uploads.items.first?.error != nil }
        let id = try #require(uploads.items.first?.id)
        #expect(uploads.items.first?.data == Data("hello".utf8))
        ui.switchSession(from: first, to: second, demo: false)
        #expect(ui.uploads.items.isEmpty)
        uploads.retry(id, client: client, session: "first")
        try await wait { uploads.ready }
        #expect(uploads.items.first?.uploaded?.sessionId == "first")
        ui.switchSession(from: second, to: first, demo: false)
        #expect(ui.uploads.items.first?.id == id)
        ui.uploads.acknowledge(["attachment_2"])
        #expect(ui.uploads.items.isEmpty)
    }
    // Regression: renaming a server rebuilt the session view, and the model
    // load it cancelled showed URLSession's "cancelled" error above the composer.
    @Test func aCancelledModelLoadIsNotAnError() async {
        let client = ComposerMock(), configuration = ComposerConfiguration()
        await client.failModels(URLError(.cancelled))
        await configuration.load(client: client)
        #expect(configuration.error == nil)
        await client.failModels(ClientError.http(503))
        await configuration.load(client: client)
        #expect(configuration.error == ClientError.http(503).localizedDescription)
    }
    @Test func draftsOfOtherSessionsFollowTheirServersNewName() {
        let ui = SessionUIState(demo: false)
        ui.draft = "for later"
        ui.switchSession(from: SessionIdentity(server: "vps", session: "a"), to: SessionIdentity(server: "vps", session: "b"), demo: false)
        ui.serverRenamed(from: "vps", to: "cloud")
        ui.switchSession(from: SessionIdentity(server: "cloud", session: "b"), to: SessionIdentity(server: "cloud", session: "a"), demo: false)
        #expect(ui.draft == "for later")
    }
    @Test func pendingPasteboardAttachmentBlocksSubmissionUntilProviderResolves() async throws {
        let client = ComposerMock(), uploads = ComposerAttachments()
        let id = try #require(uploads.reserve(filename: "Pasted image.png"))
        #expect(uploads.items.count == 1)
        #expect(!uploads.ready)
        uploads.add(filename: "note.txt", data: Data("hello".utf8), client: client, session: "first", reserved: id)
        #expect(uploads.items.count == 1)
        #expect(!uploads.ready)
        try await wait { uploads.items.first?.error != nil }
        #expect(!uploads.ready)
        uploads.remove(id)
        #expect(uploads.ready)
    }

    @Test func removingAnUploadPreventsLateCompletionFromRestoringIt() async throws {
        let client = ComposerMock(), uploads = ComposerAttachments()
        uploads.add(filename: "note.txt", data: Data("hello".utf8), client: client, session: "first")
        try await wait { uploads.items.first?.error != nil }
        let id = try #require(uploads.items.first?.id)
        uploads.retry(id, client: client, session: "first")
        uploads.remove(id)
        try await Task.sleep(for: .milliseconds(60))
        #expect(uploads.items.isEmpty)
        #expect(uploads.readyIDs == [])
    }
    @Test func guidedResponsesUseOptionIdentitiesEvenWhenLabelsMatch() throws {
        let request = WireInteractionRequest(id: "interaction_test", sessionId: "s", turnId: "r", toolCallId: "t",
            kind: try #require(WireInteractionKind(rawValue: "guided")), title: "Plan", detail: nil, options: nil,
            questions: [.init(id: "question_a", prompt: "Choose", detail: nil,
                kind: try #require(WireInteractionQuestionKind(rawValue: "select")), required: true,
                options: [.init(id: "option_a", label: "Same label", detail: nil), .init(id: "option_b", label: "Same label", detail: nil)]),
                .init(id: "question_b", prompt: "More?", detail: nil, kind: try #require(WireInteractionQuestionKind(rawValue: "text")), required: false, options: nil)],
            createdAt: "2026-09-13T00:00:00Z")
        let flow = try InteractionFlow(request: request)
        #expect(flow.choose(1) == false)
        #expect(flow.skip())
        let response = try #require(flow.response(cancelled: false))
        #expect(response.requestId == "interaction_test")
        #expect(response.answers?["question_a"]?.optionIds == ["option_b"])
        #expect(response.answers?["question_b"]?.skipped == true)
        let cancellation = try #require(flow.response(cancelled: true))
        #expect(cancellation.cancelled == true)
        #expect(cancellation.answers == nil)
    }
    private func png() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 4, height: 3, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
    @Test func imagesTheModelRejectsAreRemovedWithANotice() async throws {
        let client = ComposerMock(), uploads = ComposerAttachments()
        uploads.add(filename: "shot.png", data: try png(), client: client, session: "first", imageRejectingModel: { "Kimi K2.6" })
        #expect(uploads.items.map(\.filename) == ["shot.png"])
        try await wait { uploads.items.isEmpty }
        #expect(uploads.error == "Kimi K2.6 doesn’t accept images, so shot.png wasn’t attached.")
        #expect(await client.uploads == 0)
    }
    @Test func textFilesUploadWhenTheModelRejectsImages() async throws {
        let client = ComposerMock(), uploads = ComposerAttachments()
        uploads.add(filename: "note.txt", data: Data("hello".utf8), client: client, session: "first", imageRejectingModel: { "Kimi K2.6" })
        try await wait { uploads.items.first?.busy == false }
        #expect(uploads.items.map(\.filename) == ["note.txt"])
        #expect(uploads.items.first?.isImage == false)
        #expect(uploads.error == nil)
        #expect(await client.uploads == 1)
    }
    @Test func imagesUploadWhenTheModelAcceptsThem() async throws {
        let client = ComposerMock(), uploads = ComposerAttachments()
        uploads.add(filename: "shot.png", data: try png(), client: client, session: "first", imageRejectingModel: { nil })
        try await wait { uploads.items.first?.busy == false }
        #expect(uploads.items.map(\.filename) == ["shot.png"])
        #expect(uploads.items.first?.isImage == true)
        #expect(uploads.error == nil)
        #expect(await client.uploads == 1)
    }
    @Test func imageRejectionFollowsSessionInputs() throws {
        let models = try JSONDecoder().decode([WireModelCapability].self, from: Data(#"""
        [{"id":"opencode-go/kimi-k2.6","name":"Kimi K2.6","provider":"opencode-go","api":"openai-chat-completions","contextWindow":10000,"available":true}]
        """#.utf8))
        #expect(SessionStore.imageRejectingModel(inputs: ["text"], model: "opencode-go/kimi-k2.6", models: models) == "Kimi K2.6")
        #expect(SessionStore.imageRejectingModel(inputs: ["text", "image"], model: "opencode-go/kimi-k2.6", models: models) == nil)
        #expect(SessionStore.imageRejectingModel(inputs: nil, model: "opencode-go/kimi-k2.6", models: models) == nil)
    }
    @Test func stagedImagesBlockSendingWhileTheModelRejectsImages() {
        var session = SessionExcerpt(id: "a", title: "Session", sourceTitle: "Test", model: "opencode-go/kimi-k2.6",
            thinking: "off", workspace: "Test", date: "", messages: [])
        session.inputs = ["text"]
        let store = SessionStore(fixture: Fixture(sessions: [session]), client: ComposerMock())
        store.ui.uploads.items = [.init(id: UUID(), filename: "note.txt", busy: false)]
        #expect(store.imageRejectingModel == "kimi-k2.6")
        #expect(!store.hasRejectedImages)
        store.ui.uploads.items.append(.init(id: UUID(), filename: "shot.png", busy: false, isImage: true))
        #expect(store.hasRejectedImages)
    }
    @Test func attachmentIdentityDeduplicationPreservesPresentationOrder() {
        #expect(ComposerAttachments.uniqueIDs(["attachment_z", "attachment_a", "attachment_z", "attachment_b"]) ==
            ["attachment_z", "attachment_a", "attachment_b"])
    }
    @Test func composerModelSelectorShowsProviderIdentity() throws {
        let models = try JSONDecoder().decode([WireModelCapability].self, from: Data(#"""
        [{"id":"first/echo","name":"Echo","provider":"first","api":"test","contextWindow":10000,"available":true},
         {"id":"second/echo","name":"Echo","provider":"second","api":"test","contextWindow":10000,"available":true}]
        """#.utf8))
        #expect(models.map(ComposerView.modelLabel) == ["Echo · first", "Echo · second"])
        #expect(models.map(ComposerModelPicker.rowDescription) ==
            ["first/echo · 10k context", "second/echo · 10k context"])
        #expect(ComposerView.activeModelLabel(id: "second/echo", models: models) == "Echo")
        #expect(ComposerView.activeModelLabel(id: "third/echo", models: models) == "echo")
    }
    @Test func thinkingLevelsComeFromTheSelectedModel() throws {
        let models = try JSONDecoder().decode([WireModelCapability].self, from: Data(#"""
        [{"id":"anthropic/opus","name":"Opus 4.6","provider":"anthropic","api":"test","contextWindow":1000000,"available":true,
          "thinkingLevels":["off","low","medium","high"]},
         {"id":"moonshot/kimi","name":"Kimi K2","provider":"moonshot","api":"test","contextWindow":256000,"available":true}]
        """#.utf8))
        #expect(ComposerView.thinkingLevels(model: "anthropic/opus", models: models) == ["off", "low", "medium", "high"])
        #expect(ComposerView.thinkingLevels(model: "moonshot/kimi", models: models) == [])
    }
    @Test func modelPopoverSitsAboveTheChipOnScreen() {
        let chip = NSRect(x: 100, y: 40, width: 110, height: 24)
        #expect(AnchoredPopover.frame(anchor: chip, size: CGSize(width: 320, height: 200),
                                           screen: NSRect(x: 0, y: 0, width: 1440, height: 900))
            == NSRect(x: 100, y: 70, width: 320, height: 200))
        // Near the screen's right edge the card shifts left; near the top it is cut to fit.
        #expect(AnchoredPopover.frame(anchor: NSRect(x: 1300, y: 760, width: 110, height: 24),
                                           size: CGSize(width: 320, height: 200),
                                           screen: NSRect(x: 0, y: 0, width: 1440, height: 900))
            == NSRect(x: 1120, y: 790, width: 320, height: 110))
    }
    @Test func diffPopoversHangBelowTheirControl() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let target = NSRect(x: 200, y: 700, width: 100, height: 22)
        #expect(AnchoredPopover.frame(anchor: target, size: CGSize(width: 320, height: 200), screen: screen, edge: .below)
            == NSRect(x: 200, y: 494, width: 320, height: 200))
        // The view menu lines up with the ⋯ button's right edge; near the
        // bottom of the screen the card is cut to fit.
        #expect(AnchoredPopover.frame(anchor: NSRect(x: 1000, y: 120, width: 22, height: 22), size: CGSize(width: 188, height: 200),
                                      screen: screen, edge: .below, alignment: .trailing)
            == NSRect(x: 834, y: 0, width: 188, height: 114))
    }
    @Test func composerModelPickerFormatsContextLikeTUI() {
        #expect(ComposerModelPicker.contextLabel(0) == nil)
        #expect(ComposerModelPicker.contextLabel(999) == "999")
        #expect(ComposerModelPicker.contextLabel(1_000) == "1k")
        #expect(ComposerModelPicker.contextLabel(131_072) == "131k")
        #expect(ComposerModelPicker.contextLabel(999_999) == "999k")
        #expect(ComposerModelPicker.contextLabel(1_000_000) == "1.0M")
        #expect(ComposerModelPicker.contextLabel(1_048_576) == "1.0M")
    }
    @Test func composerModelPickerCapsVisibleHeight() throws {
        #expect(ComposerModelPicker.listHeight(count: 0) == 36)
        #expect(ComposerModelPicker.listHeight(count: 3) == 92)
        #expect(ComposerModelPicker.listHeight(count: 100) == 300)
        let data = "[" + (0..<100).map { index in
            "{\"id\":\"provider/model\(index)\",\"name\":\"Model \(index)\",\"provider\":\"provider\",\"api\":\"test\",\"contextWindow\":10000,\"available\":true}"
        }.joined(separator: ",") + "]"
        let models = try JSONDecoder().decode([WireModelCapability].self, from: Data(data.utf8))
        let theme = ThemeConfiguration.decode("").theme(dark: false)
        let host = NSHostingView(rootView: ComposerModelPicker(models: models, selectedID: "provider/model50",
            select: { _ in }, reload: {}, dismiss: {}).environment(\.mica, theme))
        #expect(host.fittingSize.width == 320)
        #expect(host.fittingSize.height == 300)
    }
    @Test func theModelPickerAsksForTheCatalogWhenItOpens() async throws {
        let theme = ThemeConfiguration.decode("").theme(dark: false)
        var opened = 0
        let host = NSHostingView(rootView: ComposerModelPicker(models: [], selectedID: "",
            select: { _ in }, reload: {}, dismiss: {}, opened: { opened += 1 }).environment(\.mica, theme))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 320, height: 300))
        window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        try await eventually { opened == 1 }
        #expect(opened == 1)
    }
    @Test func configurationConflictRefreshesAuthoritativeMetadata() async throws {
        let configuration = ComposerConfiguration()
        var session = try Fixture.load().sessions[0]
        session.configurationRevision = 7
        var refreshes = 0
        await configuration.change(client: ComposerMock(), session: session, model: "provider/model", thinking: "medium") { refreshes += 1 }
        #expect(refreshes == 1)
        #expect(configuration.error != nil)
        #expect(configuration.changing == false)
    }
}
