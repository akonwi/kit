import KitStreamingMarkdown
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

    @Test func deliverySpansThreeBeatsThenBacklogRampsGradually() {
        let draft = PacedAssistantDraft(settings: StreamingSettings())
        let delivery = String(repeating: "one two ", count: 6)
        draft.receive(AssistantDraft(id: "m", text: delivery), generation: "a", schedule: false)
        for count in [16, 32, 48] {
            draft.reveal(id: "m")
            #expect(draft.paragraphs == [String(delivery.prefix(count))])
        }
        let burst = delivery + String(repeating: "a ", count: 120)
        draft.receive(AssistantDraft(id: "m", text: burst), generation: "a", schedule: false)
        for count in [64, 82, 102, 124] {
            draft.reveal(id: "m")
            #expect(draft.paragraphs == [String(burst.prefix(count))])
        }
    }

    @Test func paragraphGapWaitsForVisibleTextAcrossDeliveries() {
        let draft = PacedAssistantDraft(settings: StreamingSettings())
        for suffix in ["\n", "\n\n", "\n\n\nNext."] {
            draft.receive(AssistantDraft(id: "m", text: "First." + suffix), generation: "a", schedule: false)
            draft.reveal(id: "m")
            #expect(draft.paragraphs == (suffix.hasSuffix("Next.") ? ["First.", "Next."] : ["First."]))
        }
    }

    @Test func softWrapAndBlankLineAcrossReveals() {
        let draft = PacedAssistantDraft(settings: StreamingSettings())
        var source = ""
        for delta in ["First line.\n", "Soft wrap.\n", "\nNext block."] {
            source += delta
            draft.receive(AssistantDraft(id: "m", text: source), generation: "a", schedule: false)
            draft.reveal(id: "m")
        }
        #expect(draft.paragraphs == ["First line. Soft wrap.", "Next block."])
        let blocks = "Intro.\n## Title\nBody\nwrap.\n```swift\ncode\n```\nAfter."
        #expect(PacedAssistantDraft.prosePrefix(blocks) == "Intro.\n## Title\nBody wrap.\nAfter.")
    }

    @Test func wordJoinersWaitForTheRestOfTheToken() {
        for (start, end) in [("well-", "paced."), ("don'", "t!"), ("we’", "re."), ("longerthanonebeat-", "word.")] {
            let draft = PacedAssistantDraft(settings: StreamingSettings())
            draft.receive(AssistantDraft(id: "m", text: start), generation: "a", schedule: false)
            #expect(!draft.reveal(id: "m"))
            draft.receive(AssistantDraft(id: "m", text: start + end), generation: "a", schedule: false)
            draft.reveal(id: "m")
            #expect(draft.paragraphs == [start + end])
        }
    }

    @Test func headingAndProseRemainReadableAcrossSplitFences() {
        #expect(PacedAssistantDraft.prosePrefix("## Overview\nHere is **the change**.\n``") == "## Overview\nHere is **the change**.")
        #expect(PacedAssistantDraft.prosePrefix("## Overview\nHere is **the change**.\n```swift\nprivate code\n``") == "## Overview\nHere is **the change**.")
        #expect(PacedAssistantDraft.prosePrefix("## Overview\nHere is **the change**.\n```swift\nprivate code\n```\nAfter the code.") == "## Overview\nHere is **the change**.\nAfter the code.")
    }

    @Test func newGenerationAndCompletionClearProvisionalText() {
        let draft = PacedAssistantDraft(settings: StreamingSettings())
        draft.receive(AssistantDraft(id: "m", text: "First phrase."), generation: "a", schedule: false)
        draft.reveal(id: "m")
        #expect(draft.id == "m")
        #expect(draft.paragraphs == ["First phrase."])
        draft.receive(AssistantDraft(id: "m", text: "Different phrase."), generation: "b", schedule: false)
        #expect(draft.id == nil)
        draft.reveal(id: "m")
        #expect(draft.paragraphs == ["Different "])
        draft.reveal(id: "m")
        #expect(draft.paragraphs == ["Different phrase."])
        draft.receive(nil, generation: "b", schedule: false)
        #expect(draft.id == nil)
        #expect(draft.paragraphs.isEmpty)
    }

    @Test func formattedTailKeepsTheHeadingAndClosesOpenSpansForDisplay() throws {
        let draft = PacedAssistantDraft(settings: StreamingSettings())
        var source = "## Overview\n\nA **clear "
        func drain() {
            draft.receive(AssistantDraft(id: "m", text: source), generation: "a", schedule: false)
            while draft.reveal(id: "m") {}
        }
        drain()
        #expect(draft.blocks == MarkdownContent(source: "## Overview\n\nA **clear**", links: .web).blocks)
        source += "choice** is `swift "
        drain()
        #expect(draft.blocks == MarkdownContent(source: "## Overview\n\nA **clear choice** is `swift`", links: .web).blocks)
        source += "test` with *emphasis*."
        drain()
        #expect(draft.blocks == MarkdownContent(source: source, links: .web).blocks)
        let plain = VStack(alignment: .leading, spacing: MarkdownDocumentRow.blockSpacing) {
            Text(verbatim: "Overview")
            Text(verbatim: "A clear choice is swift test with emphasis.")
        }.font(.kit(size: 14)).lineSpacing(5)
        for width in [240.0, 480.0] {
            let preview = ImageRenderer(content: AssistantDraftRow(draft: draft).frame(width: width))
            let final = ImageRenderer(content: MarkdownView(source: source).frame(width: width))
            let baseline = ImageRenderer(content: plain.frame(width: width))
            let height = try #require(preview.cgImage?.height)
            #expect(height == final.cgImage?.height)
            print("draft width=\(width) plain=\(try #require(baseline.cgImage?.height)) rich=\(height)")
        }
    }

    @Test func settledBlocksStayInertAcrossLaterFormatting() {
        let draft = PacedAssistantDraft(settings: StreamingSettings())
        for suffix in ["", "\n\nNew **phrase**.", "\n\nNew **phrase**. More."] {
            draft.receive(AssistantDraft(id: "m", text: "## [Guide](https://example.com) " + suffix),
                          generation: "a", schedule: false)
            while draft.reveal(id: "m") {}
            #expect(draft.blocks.first == .heading(2, AttributedString("Guide")))
        }
    }

    @Test func quotedFencesWaitForCompletion() {
        let source = "Intro.\n> ```swift\n> let x = 2\n> ```\nAfter."
        #expect(PacedAssistantDraft.prosePrefix(source) == "Intro.\nAfter.")
    }

    @Test func authoritativeCompletionKeepsRowIDAndMarksFinalArrival() {
        let draft = PacedAssistantDraft(settings: StreamingSettings()), workspace = WorkspaceState(demo: false)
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
        draft.receive(AssistantDraft(id: "m", text: "Overview."), generation: "a", schedule: false)
        draft.reveal(id: "m")
        adapter.receive(input([prompt]))
        #expect(adapter.indices["message:m"] == 1)
        #expect(adapter.messages.last?.role == "assistant-draft")
        draft.receive(nil, generation: "a", schedule: false)
        let final = TranscriptMessage(id: "m", role: "assistant", text: TranscriptScrollBench.reply(4), tools: [])
        adapter.receive(input([prompt, final]))
        #expect(adapter.indices == ["message:q": 0, "message:m": 1])
        #expect(adapter.messages.last?.text == final.text)
        #expect(adapter.arrival == "message:m")
    }

}

private extension PacedAssistantDraft {
    var paragraphs: [String] {
        blocks.map {
            switch $0 {
            case .paragraph(let text), .heading(_, let text): String(text.characters)
            default: "unsupported"
            }
        }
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
        let draft = PacedAssistantDraft(fadeEnabled: true)
        let theme = MicaTheme(dark: false)
        let source = "## A softer arrival\n\nThe first words stay still while **each new phrase** comes into focus. You can keep reading without losing your place.\n\nTry running `swift test` in the project directory. The output will show which checks passed and where to look next.\n\n### One more detail\n\nWhen the reply finishes, the final Markdown takes over *immediately*."
        for i in 0..<200 {
            let date = Date(timeIntervalSinceReferenceDate: Double(i) / 40)
            if i % 12 == 0 {
                let text = String(source.prefix((i / 12 + 1) * 32))
                draft.receive(AssistantDraft(id: "a", text: text), generation: "a", schedule: false)
            }
            if i % 3 == 0 { draft.reveal(id: "a", at: date) }
            let painted = draft.fades.paint(draft.blocks, at: date, color: theme.text)
            let view = HStack(alignment: .top, spacing: 24) {
                ForEach([false, true], id: \.self) { fade in
                    VStack(alignment: .leading, spacing: 18) {
                        Text(fade ? "B   /   Soft arrival" : "A   /   Full contrast").foregroundStyle(theme.muted)
                        if i >= 160 { MarkdownView(source: source) }
                        else { MarkdownBlocks(blocks: fade ? painted : draft.blocks) }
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
        #expect(draft.blocks == MarkdownContent(source: source, links: .web).blocks)
    }
}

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
