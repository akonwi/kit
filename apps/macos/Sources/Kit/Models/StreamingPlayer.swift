import SwiftUI

struct StreamingPlaygroundApp: App {
    init() { Typography.registerFonts() }
    var body: some Scene {
        Window("Streaming Playground", id: "streaming-playground") {
            StreamingPlayground()
        }.defaultSize(width: 990, height: 640)
    }
}

enum StreamingDelivery: String, Codable, CaseIterable {
    case steady = "Steady", bursts = "Bursts", instant = "Instant"
}

struct StreamingSettings: Codable, Equatable {
    var intervalMS = 75.0
    var phraseSize = 16.0
    var fadeMS = 180.0
    var opacity = 12.0
    var acceleration = 12.0
    var delivery = StreamingDelivery.steady
    static let reading = Self(intervalMS: 120, phraseSize: 7, fadeMS: 300, opacity: 20, acceleration: 1)
    static let slower = Self(intervalMS: 135, phraseSize: 10, fadeMS: 360, opacity: 16, acceleration: 0)
}

@MainActor @Observable final class StreamingPlayer {
    let source = """
    ## What changed

    I found the delay in the transcript. Every time a new phrase arrived, the app measured the entire answer again, including paragraphs you had already read.

    The fix keeps those paragraphs in place. Only **the newest text** needs a fresh measurement, so you can keep reading the first sentence while the rest of the answer arrives.

    ## How I checked it

    I ran `swift test` and replayed the same reply at two window sizes. The narrow window wrapped earlier, but the line I was reading stayed in view.

    The last check was a burst of text just before completion. Instead of filling the window in one step, the remaining words now appear *a phrase at a time*.
    """
    let draft = PacedAssistantDraft(fadeEnabled: true)
    private(set) var revision = 0
    private(set) var saveError: String?
    private let file: URL
    private var playback: Task<Void, Never>?
    var finished: Bool { draft.id == nil }
    var status: String { finished ? "Complete" : draft.finishing ? "Catching up" : "Streaming" }
    var settings: StreamingSettings {
        didSet {
            draft.tuning = settings
            save()
            if settings.delivery != oldValue.delivery { replay() }
        }
    }

    init(file: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Kit Streaming Playground/settings.json")) {
        self.file = file
        settings = (try? JSONDecoder().decode(StreamingSettings.self, from: Data(contentsOf: file))) ?? .slower
        draft.tuning = settings
        save()
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(settings).write(to: file, options: .atomic)
            saveError = nil
        } catch { saveError = error.localizedDescription }
    }

    func restoreDefaults() { preset(StreamingSettings()) }
    func slowerPreset() { preset(.slower) }
    private func preset(_ value: StreamingSettings) {
        var next = value
        next.delivery = settings.delivery
        settings = next
        replay()
    }

    func skip() {
        playback?.cancel()
        playback = nil
        draft.reset()
    }

    func replay() {
        skip()
        revision += 1
        let id = String(revision)
        let pattern: [(Int, Int)]
        switch settings.delivery {
        case .steady: pattern = [(24, 180)]
        case .bursts: pattern = [(38, 600), (120, 100), (52, 800), (96, 300)]
        case .instant: pattern = [(source.count, 0)]
        }
        let final = TranscriptMessage(id: id, role: "assistant", text: source, tools: [])
        draft.receive(AssistantDraft(id: id, text: String(source.prefix(pattern[0].0))), generation: id)
        playback = Task { [draft, source] in
            var count = pattern[0].0, index = 0
            while count < source.count {
                do { try await Task.sleep(for: .milliseconds(pattern[index].1)) } catch { return }
                guard !Task.isCancelled else { return }
                index = (index + 1) % pattern.count
                count += pattern[index].0
                draft.receive(AssistantDraft(id: id, text: String(source.prefix(count))), generation: id)
            }
            guard !Task.isCancelled else { return }
            draft.complete(final, generation: id)
        }
    }
}
