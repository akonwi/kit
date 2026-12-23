import Foundation
import KitPresentation
import KitStreamingMarkdown
import KitTranscript
import Testing
@testable import Kit

struct StreamingConformanceTests {
}

#if DEBUG || KIT_STREAMING_PLAYGROUND
extension StreamingConformanceTests {
    @Test(arguments: StreamingExample.allCases.filter { $0 != .custom })
    func pacedFramesMatchKit(_ example: StreamingExample) {
        let text = example.source
        var document = StreamingDocument(links: .kit)
        var rest = text[...]
        // Stagger deliveries independently of visible phrase boundaries.
        for tick in 0...text.count {
            if !rest.isEmpty && tick.isMultiple(of: 3) {
                let chunk = rest.prefix([38, 120, 52, 96][tick / 3 % 4])
                rest = rest[chunk.endIndex...]
                document.append(String(chunk), final: rest.isEmpty)
            }
            document.reveal(phraseSize: 7, acceleration: 1)
            let prefix = String(text.prefix(document.visibleCount))
            let reference = MarkdownContent(source: prefix, links: .kit)
            guard document.blocks == reference.blocks else {
                Issue.record("\(example) diverged at character \(document.visibleCount)")
                return
            }
            if document.preview.pending == nil {
                #expect(document.preview.blocks == reference.blocks)
            }
            if document.finished { break }
        }
        #expect(document.finished)
        #expect(document.source == text)
        #expect(document.visibleCount == text.count)
    }

    @MainActor @Test func interruptionUsesVisibleSourceAndReplayRestoresOriginal() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let player = StreamingPlayer(file: file)
        let full = "```mermaid\nflowchart LR\nA --> B\n```\n\nAfter the diagram."
        player.useCustom(full)
        player.step()
        #expect(player.document.preview.pending == .diagram)
        player.interrupt()
        let prefix = String(full.prefix(24))
        #expect(player.reference == prefix)
        #expect(player.document.preview.blocks == MarkdownContent(source: prefix, links: .kit).blocks)
        #expect(player.status == "Interrupted")
        player.replay()
        player.skip()
        #expect(player.reference == full)
        #expect(player.document.source == full)
        #expect(player.status == "Complete")
    }
}

extension StreamingConformanceTests {
    @MainActor @Test func bundledImageResolvesInGallery() throws {
        let source = StreamingExample.imagesHTML.source
        let match = try #require(MarkdownImageResolver.references(source, content: MarkdownContent(source: source, links: .kit))[0])
        #expect(match.alt == "Kit app icon")
        #expect(match.path == "kit-icon.png")
        let icon = try #require(PlaygroundImage.icon)
        #expect(icon.width > 0)
        let code = "```\n![Kit](kit-icon.png)\n```"
        #expect(MarkdownImageResolver.references(code, content: MarkdownContent(source: code, links: .kit)).isEmpty)
    }
}
#endif

extension StreamingConformanceTests {
    @MainActor @Test func streamDrainsAfterDeliveryWithoutAView() async throws {
        let stream = MarkdownStream(configuration: .init(interval: .milliseconds(10)))
        stream.pause()
        stream.append("Hello **world")
        stream.append("** and goodbye.")
        stream.finish()
        #expect(stream.document.ended)
        #expect(stream.document.visibleCount == 0)
        stream.resume()
        let deadline = ContinuousClock.now + .seconds(2)
        while !stream.finished && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(stream.finished)
        #expect(stream.document.preview.blocks == MarkdownContent(source: "Hello **world** and goodbye.", links: .web).blocks)
    }

    @MainActor @Test func interruptionCancelsPendingReveal() async throws {
        let stream = MarkdownStream(configuration: .init(interval: .milliseconds(10)))
        stream.append("Visible")
        stream.flush()
        stream.append(" but still buffered")
        stream.interrupt()
        stream.append(" late delivery")
        try await Task.sleep(for: .milliseconds(30))
        #expect(stream.finished)
        #expect(stream.document.source == "Visible")
        #expect(stream.document.visibleCount == 7)
    }
}
