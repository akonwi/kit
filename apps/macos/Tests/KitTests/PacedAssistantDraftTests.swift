import KitPresentation
@_spi(Testing) import KitStreamingMarkdown
import KitTranscript
import SwiftUI
import Testing
@testable import Kit

@MainActor struct PacedAssistantDraftTests {
    @Test func firstPhraseIsBoundedAndPreservesGraphemes() {
        let input = "A line of text with a clear word boundary and more words."
        #expect(input.prefix(PacedAssistantDraft.revealCount(in: input[...])) == "A line of text ")
        #expect(PacedAssistantDraft.revealCount(in: "not-comple"[...]) == 0)
        let repeated = String(repeating: "👩🏽‍🔬", count: 200)
        #expect(PacedAssistantDraft.revealCount(in: repeated[...]) == 40)
    }

    @Test func snapshotsStreamFencesAndReplaceCorrections() {
        let draft = PacedAssistantDraft()
        for text in ["Intro.\n\n```swift\nlet n = 1\n", "Intro.\n\n```swift\nlet n = 1\n```\n\nAfter.", "Corrected reply."] {
            draft.receive(AssistantDraft(id: "m", text: text), generation: "a")
            draft.stream.flush()
            #expect(draft.stream.document.preview.blocks == MarkdownContent(source: text, links: .kit).blocks)
        }
        draft.receive(AssistantDraft(id: "m", text: "New generation."), generation: "b")
        #expect(draft.stream.document.source == "New generation.")
        draft.complete(nil, generation: "b")
        #expect(draft.id == nil)
    }

    @Test func matchingCompletionDrainsThenReleasesDraft() async throws {
        let draft = PacedAssistantDraft()
        draft.receive(AssistantDraft(id: "m", text: "First words"), generation: "a")
        let final = TranscriptMessage(id: "m", role: "assistant", text: "First words here.", tools: [])
        draft.complete(final, generation: "a")
        #expect(draft.finishing)
        #expect(draft.id == "m")
        let deadline = ContinuousClock.now + .seconds(2)
        while draft.finishing && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(draft.id == nil)
    }

    @Test func immediateRevealFlushesTheBacklogAndPersistsAcrossReplies() {
        let draft = PacedAssistantDraft()
        let text = "A long reply with several words waiting for their scheduled reveal."
        draft.receive(AssistantDraft(id: "m", text: text), generation: "a")
        #expect(draft.stream.document.visibleCount < text.count)
        draft.setImmediateReveal(true)
        #expect(draft.stream.document.visibleCount == text.count)
        #expect(draft.stream.testFades.latest == nil)

        let continuation = text + " A partial"
        draft.receive(AssistantDraft(id: "m", text: continuation), generation: "a")
        #expect(draft.stream.document.visibleCount == continuation.count)
        let final = TranscriptMessage(id: "m", role: "assistant", text: continuation + " word.", tools: [])
        draft.complete(final, generation: "a")
        #expect(draft.id == nil)
        #expect(!draft.finishing)

        draft.receive(AssistantDraft(id: "n", text: text), generation: "b")
        #expect(draft.stream.document.visibleCount == text.count)
        draft.setImmediateReveal(false)
        draft.receive(AssistantDraft(id: "n", text: text + " unfinished"), generation: "b")
        #expect(draft.stream.document.visibleCount == text.count)
    }

    @Test func turningOnImmediateRevealDuringCatchUpHandsOffToTheFinalReply() {
        let draft = PacedAssistantDraft()
        draft.receive(AssistantDraft(id: "m", text: "First words"), generation: "a")
        let final = TranscriptMessage(id: "m", role: "assistant", text: "First words here and a longer ending.", tools: [])
        draft.complete(final, generation: "a")
        #expect(draft.finishing)
        draft.setImmediateReveal(true)
        #expect(!draft.finishing)
        #expect(draft.id == nil)
    }

    @Test func authoritativeCompletionKeepsRowIDAndMarksFinalArrival() {
        let draft = PacedAssistantDraft(), workspace = WorkspaceState(demo: false)
        let presentation = TranscriptPresentationState()
        let prompt = TranscriptMessage(id: "q", role: "user", text: "Question", tools: [])
        func input(_ messages: [TranscriptMessage]) -> NativeTranscript {
            NativeTranscript(messages: messages, hasHistory: false, historyLoading: false, historyError: nil,
                active: true, presentation: presentation, workspace: workspace, resumeRequest: 0,
                latestOutOfView: .constant(false), loadHistory: {}, theme: MicaTheme(dark: false),
                draft: draft, draftID: draft.id)
        }
        let initial = input([prompt]), adapter = NativeTranscriptCoordinator(initial)
        defer { adapter.stop() }
        adapter.receive(initial)
        draft.receive(AssistantDraft(id: "m", text: "Overview."), generation: "a")
        draft.stream.flush()
        adapter.receive(input([prompt]))
        #expect(adapter.indices["message:m"] == 1)
        #expect(adapter.messages.last?.role == "assistant-draft")
        draft.receive(nil, generation: "a")
        let final = TranscriptMessage(id: "m", role: "assistant", text: TranscriptScrollBench.reply(4), tools: [])
        adapter.receive(input([prompt, final]))
        #expect(adapter.indices == ["message:q": 0, "message:m": 1])
        #expect(adapter.messages.last?.text == final.text)
        #expect(adapter.arrival == "message:m")
    }

}

extension PacedAssistantDraftTests {
    @Test func independentFadesSettleWithoutReplayingThePrefix() {
        let date = Date(timeIntervalSinceReferenceDate: 0)
        let first = MarkdownContent.Block.paragraph(AttributedString("Hello 👋 "))
        let second = MarkdownContent.Block.paragraph(AttributedString("Hello 👋 world."))
        var fades = DraftFades()
        fades.append(first, at: 0, replacing: nil, date: date)
        fades.append(second, at: 0, replacing: first, date: date.addingTimeInterval(0.075))
        func frame(_ offset: Double) -> [MarkdownContent.Block] {
            fades.paint([second], at: date.addingTimeInterval(offset), color: .primary)
        }
        if case .paragraph(let value) = frame(0.21).first {
            let settled = value.runs.filter { $0.foregroundColor == nil }
            let fading = value.runs.filter { $0.foregroundColor != nil }
            #expect(settled.map { String(value[$0.range].characters) } == ["Hello 👋 "])
            #expect(fading.map { String(value[$0.range].characters) } == ["world."])
        } else { Issue.record("Expected the growing paragraph") }
        #expect(frame(0.26) == [second])
        fades.append(first, at: 0, replacing: second, date: date.addingTimeInterval(0.1))
        #expect(fades.latest == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KIT_DRAFT_FRAMES"] != nil))
    func renderComparison() throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["KIT_DRAFT_FRAMES"]))
        let draft = PacedAssistantDraft()
        let theme = MicaTheme(dark: false)
        let source = "## A softer arrival\n\nThe first words stay still while **each new phrase** comes into focus. You can keep reading without losing your place.\n\nTry running `swift test` in the project directory. The output will show which checks passed and where to look next.\n\n### One more detail\n\nWhen the reply finishes, the final Markdown takes over *immediately*."
        for i in 0..<200 {
            let date = Date(timeIntervalSinceReferenceDate: Double(i) / 40)
            if i % 12 == 0 {
                let text = String(source.prefix((i / 12 + 1) * 32))
                draft.receive(AssistantDraft(id: "a", text: text), generation: "a")
            }
            if i % 3 == 0 { draft.stream.reveal(step: false, date: date) }
            let painted = draft.stream.testFades.paint(draft.stream.document.preview.blocks, at: date, color: theme.text)
            let view = HStack(alignment: .top, spacing: 24) {
                ForEach([false, true], id: \.self) { fade in
                    VStack(alignment: .leading, spacing: 18) {
                        Text(fade ? "B   /   Soft arrival" : "A   /   Full contrast").foregroundStyle(theme.muted)
                        if i >= 160 { MarkdownView(source: source) }
                        else { MarkdownBlocks(blocks: fade ? painted : draft.stream.document.preview.blocks) }
                    }.frame(width: 380, alignment: .leading)
                }
            }.font(.kit(size: 14)).foregroundStyle(theme.text).environment(\.mica, theme)
                .frame(width: 840, height: 360, alignment: .top).padding(.top, 20).background(theme.surface)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: folder.appendingPathComponent(String(format: "%04d.png", i)))
        }
        #expect(draft.stream.document.preview.blocks == MarkdownContent(source: source, links: .web).blocks)
    }
}

#if DEBUG || KIT_STREAMING_PLAYGROUND
extension PacedAssistantDraftTests {
    @Test func playgroundReplaysAndPersistsTuning() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let player = StreamingPlayer(file: file)
        #expect(player.settings == .reading)
        player.settings.phraseSize = 4
        player.settings.delivery = .instant
        player.togglePause()
        #expect(player.paused)
        #expect(player.delivered == player.source.count)
        #expect(StreamingPlayer(file: file).settings == player.settings)
        player.skip()
        #expect(player.finished)
        player.restoreDefaults()
        player.settings.delivery = .steady
        player.step()
        #expect(player.visibleCount == 24)
        player.step()
        #expect(player.visibleCount == 48)
        player.useCustom("## Test\n\nHello 👋")
        player.skip()
    }
}

extension PacedAssistantDraftTests {
    @Test func galleryMatchesMarkdownAcrossDeliveries() {
        for example in StreamingExample.allCases where example != .custom {
            var stream = StreamingDocument(links: .web)
            let source = example.source
            var rest = source[...]
            while !rest.isEmpty {
                let next = rest.prefix(37)
                stream.append(String(next))
                rest = rest[next.endIndex...]
                stream.reveal(phraseSize: 7, acceleration: 1, step: true)
                let expected = MarkdownContent(source: stream.source, links: .web)
                #expect(stream.blocks == expected.blocks, "\(example) after \(stream.visibleCount)")
            }
            stream.append("", final: true)
            #expect(stream.source == source)
            #expect(stream.finished)
        }
    }
}

extension PacedAssistantDraftTests {
    @Test func playgroundUsesKitPreferencesAndTracksSystemAppearance() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let system = SystemAppearance(scheme: .dark)
        let preferences = PlaygroundAppearance(defaults: defaults)
        #expect(preferences.theme(system: system, installed: []).dark)
        system.update(.light)
        #expect(preferences.theme(system: system, installed: []).dark == false)
        defaults.set("dark", forKey: "appearance")
        #expect(PlaygroundAppearance(defaults: defaults).theme(system: system, installed: []).dark)
        defaults.set(ThemeConfiguration(light: "mica-dark", dark: "mica-light").json, forKey: "themeConfiguration")
        #expect(PlaygroundAppearance(defaults: defaults).theme(system: system, installed: []).dark == false)
    }
}
#endif

extension PacedAssistantDraftTests {
    @Test func richFencePreviewWaitsForClosure() {
        for (language, kind) in [("mermaid", StreamingDocument.Pending.diagram), ("stat", .figure)] {
            var stream = StreamingDocument(links: .web)
            let body = language == "mermaid" ? "graph TD\nA --> B" : "120 reviews"
            let opening = "```" + language
            for character in opening + "\n" + body + "\n``" {
                stream.append(String(character))
                stream.reveal(phraseSize: 1, acceleration: 0, step: true)
                #expect(stream.preview.blocks.isEmpty)
                if stream.visibleCount >= opening.count { #expect(stream.preview.pending == kind) }
            }
            stream.append("`\n")
            stream.reveal(phraseSize: 1, acceleration: 0, step: true)
            #expect(stream.preview.pending == nil)
            #expect(stream.preview.blocks == MarkdownContent(source: stream.source, links: .web).blocks)
        }
    }

    @Test func ordinaryCodeStreamsAndUnclosedFencesFallBack() {
        var stream = StreamingDocument(links: .web)
        stream.append("```swift\nlet value = 1\n")
        stream.reveal(phraseSize: 1, acceleration: 0, step: true)
        #expect(stream.preview.blocks == [.code("swift", "let value = 1\n")])
        stream.append("```\n\n> ```mermaid\n> graph TD\n")
        stream.reveal(phraseSize: 1, acceleration: 0, step: true)
        #expect(stream.preview.pending == .diagram)
        stream.append("", final: true)
        #expect(stream.preview.blocks == MarkdownContent(source: stream.source, links: .web).blocks)
        #expect(stream.preview.pending == nil)
    }
}

extension PacedAssistantDraftTests {
    @Test func figureCardUsesKindUntilTitleIsComplete() {
        var stream = StreamingDocument(links: .web)
        stream.append("```stat title=\"This")
        stream.reveal(phraseSize: 1, acceleration: 0, step: true)
        #expect(stream.figureLabel == "STAT")
        stream.append(" week\"\n120 reviews\n")
        stream.reveal(phraseSize: 1, acceleration: 0, step: true)
        #expect(stream.figureLabel == "THIS WEEK")
    }
}
