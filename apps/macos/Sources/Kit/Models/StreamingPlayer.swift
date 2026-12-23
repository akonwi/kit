#if DEBUG || KIT_STREAMING_PLAYGROUND
import KitPresentation
import KitStreamingMarkdown
import KitTranscript
import SwiftUI

struct StreamingPlaygroundApp: App {
    init() { Typography.registerFonts() }
    var body: some Scene {
        Window("Streaming Playground", id: "streaming-playground") {
            PlaygroundWindow()
        }.defaultSize(width: 1100, height: 700)
    }
}

/// Read only Kit's appearance preferences and theme definitions. The playground
/// keeps its own defaults, home, and playback state, and needs no server.
private struct PlaygroundWindow: View {
    @Environment(\.scenePhase) private var phase
    @State private var library = NativeThemeLibrary(directory: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".kit/themes", isDirectory: true))
    @State private var preferences = PlaygroundAppearance()

    var body: some View {
        let theme = preferences.theme(system: .shared, installed: library.themes)
        StreamingPlayground()
            .environment(\.installedThemes, library.themes)
            .environment(\.mica, theme)
            .preferredColorScheme(theme.dark ? .dark : .light)
            .onChange(of: phase) { _, phase in
                if phase == .active {
                    preferences = PlaygroundAppearance()
                    library.reload()
                }
            }
    }
}

struct PlaygroundAppearance {
    private let mode: String
    private let configuration: ThemeConfiguration

    init(defaults: UserDefaults? = UserDefaults(suiteName: "com.akonwi.kit")) {
        mode = defaults?.string(forKey: "appearance") ?? "system"
        configuration = ThemeConfiguration.decode(defaults?.string(forKey: "themeConfiguration") ?? "")
    }

    @MainActor func theme(system: SystemAppearance, installed: [InstalledTheme]) -> MicaTheme {
        configuration.theme(dark: system.resolve(mode) == .dark, installed: installed)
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
    // Older tuning files contain only prose settings.
    var pulse: Bool? = nil
    var richDuration: Double? = nil
    var placeholderAnimated: Bool {
        get { pulse ?? true }
        set { pulse = newValue }
    }
    var richFadeMS: Double {
        get { richDuration ?? 320 }
        set { richDuration = newValue }
    }
    var configuration: MarkdownStream.Configuration {
        .init(interval: .milliseconds(intervalMS), phraseSize: Int(phraseSize), fadeDuration: .milliseconds(fadeMS),
              initialOpacity: opacity / 100, acceleration: Int(acceleration))
    }
    static let reading = Self(intervalMS: 120, phraseSize: 7, fadeMS: 300, opacity: 20, acceleration: 1)
    static let slower = Self(intervalMS: 135, phraseSize: 10, fadeMS: 360, opacity: 16, acceleration: 0)
}

@MainActor @Observable final class StreamingPlayer {
    let metrics = StreamingMetrics()
    var transcript = false { didSet { replay() } }
    private(set) var phase = 0
    var presentingHistory: Bool { transcript && phase < 4 }
    enum ImageMode: String, CaseIterable { case loaded = "Loaded", delayed = "Delayed", failed = "Failed" }
    var imageMode = ImageMode.loaded { didSet { replay() } }
    private(set) var images = PlaygroundImage.resolver(.loaded)
    private(set) var comparisonImages = PlaygroundImage.resolver(.loaded)
    var example = StreamingExample.prose { didSet { replay() } }
    private var custom = StreamingExample.prose.source
    var source: String { example == .custom ? custom : example.source }
    private(set) var stream = MarkdownStream(links: .kit)
    var document: StreamingDocument { stream.document }
    private(set) var paused = false
    private(set) var interrupted = false
    var reference: String { interrupted ? document.source : source }
    private var deliveryIndex = 0
    private var remaining: Substring = ""
    private(set) var delivered = 0
    var visibleCount: Int { document.visibleCount }
    func useCustom(_ source: String) {
        custom = source
        example = .custom
    }
    private(set) var revision = 0
    private(set) var saveError: String?
    private let file: URL
    private var playback: Task<Void, Never>?
    var finished: Bool { document.finished }
    var status: String { presentingHistory && !paused ? "Conversation" : interrupted ? "Interrupted" : finished ? "Complete" : paused ? "Paused" : document.ended ? "Catching up" : "Streaming" }
    var settings: StreamingSettings {
        didSet {
            stream.configuration = settings.configuration
            save()
            if settings.delivery != oldValue.delivery { replay() }
        }
    }

    init(file: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Kit Streaming Playground/settings.json")) {
        self.file = file
        settings = (try? JSONDecoder().decode(StreamingSettings.self, from: Data(contentsOf: file))) ?? .reading
        stream.configuration = settings.configuration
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

    func restoreDefaults() { preset(.reading) }
    func slowerPreset() { preset(.slower) }
    private func preset(_ value: StreamingSettings) {
        var next = value
        next.delivery = settings.delivery
        settings = next
        replay()
    }

    private var pattern: [(size: Int, delay: Int)] {
        switch settings.delivery {
        case .steady: [(24, 180)]
        case .bursts: [(38, 600), (120, 100), (52, 800), (96, 300)]
        case .instant: [(Int.max, 0)]
        }
    }

    func interrupt() {
        guard !finished else { return }
        playback?.cancel()
        paused = false
        phase = 4
        interrupted = true
        stream.interrupt()
    }

    func skip() {
        playback?.cancel()
        paused = false
        phase = 4
        if !document.ended { deliver(all: true) }
        stream.flush()
    }

    func replay() {
        playback?.cancel()
        interrupted = false
        metrics.reset()
        images = PlaygroundImage.resolver(imageMode)
        comparisonImages = PlaygroundImage.resolver(imageMode)
        phase = 0
        revision += 1
        deliveryIndex = 0
        delivered = 0
        remaining = source[...]
        stream.pause()
        stream = MarkdownStream(links: .kit, configuration: settings.configuration)
        stream.onParse = { [weak metrics] in metrics?.recordParse($0) }
        paused = false
        if !presentingHistory { deliver() }
        play()
    }

    func togglePause() {
        if finished { replay(); return }
        paused.toggle()
        if paused { playback?.cancel(); stream.pause() } else { stream.resume(); play() }
    }

    func step() {
        if finished { replay() }
        playback?.cancel()
        stream.pause()
        if presentingHistory {
            advanceHistory()
            if !presentingHistory { stream.flush() }
            paused = !finished
            return
        }
        if delivered == visibleCount && !document.ended {
            deliveryIndex = (deliveryIndex + 1) % pattern.count
            deliver()
        }
        stream.flush()
        paused = !finished
    }

    private func advanceHistory() {
        phase += 1
        if !presentingHistory { deliver() }
    }

    private func deliver(all: Bool = false) {
        let chunk = all ? remaining : remaining.prefix(pattern[deliveryIndex].size)
        delivered += chunk.count
        remaining = remaining[chunk.endIndex...]
        stream.append(String(chunk))
        if remaining.isEmpty { stream.finish() }
    }

    private var nextDeliveryDelay: Int? { document.ended ? nil : pattern[deliveryIndex].delay }

    private func play() {
        playback = Task { [weak self] in
            while self?.presentingHistory == true {
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.advanceHistory()
            }
            while let delay = self?.nextDeliveryDelay {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                deliveryIndex = (deliveryIndex + 1) % pattern.count
                deliver()
            }
        }
    }
}

/// The playground resolves only a bundled fixture, never arbitrary paths or URLs.
@MainActor enum PlaygroundImage {
    /// The standalone bundle carries the fixture. Xcode tests run from source.
    static var icon: CGImage? { (try? Data(contentsOf: fixture)).flatMap(MarkdownImageLoader.decode) }

    nonisolated static let fixture = Bundle.main.url(forResource: "kit-icon", withExtension: "png")
        ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../script/kit-icon.png").standardizedFileURL

    static func resolver(_ mode: StreamingPlayer.ImageMode) -> MarkdownImageResolver {
        MarkdownImageResolver { path in
            guard path == "kit-icon.png", mode != .failed else { return nil }
            if mode == .delayed { try? await Task.sleep(for: .seconds(2)) }
            return (try? Data(contentsOf: fixture)).flatMap(MarkdownImageLoader.decode)
        }
    }
}

struct StreamingPreview: View {
    let player: StreamingPlayer

    var body: some View {
        KitStreamingMarkdownView(stream: player.stream,
                                 placeholderAnimated: player.settings.placeholderAnimated,
                                 richFadeMS: player.settings.richFadeMS)
    }
}
#endif
