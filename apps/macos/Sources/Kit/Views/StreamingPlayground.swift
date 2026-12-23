#if DEBUG || KIT_STREAMING_PLAYGROUND
import SwiftUI

struct StreamingPlayground: View {
    @Environment(\.mica) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var player = StreamingPlayer()

    @State private var comparing = false
    @State private var editing = false
    @State private var markdown = ""
    @FocusState private var editorFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                gallery
                theme.border.frame(height: 1)
                HStack(spacing: 0) {
                    if player.transcript {
                        PlaygroundTranscript(player: player).id(player.revision)
                    } else {
                        pane("Preview") {
                            StreamingPreview(player: player)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                    player.metrics.recordHeight($0, final: false)
                                }
                        }
                    }
                    if comparing {
                        theme.border.frame(width: 1)
                        pane("Reference") { MarkdownView(source: player.reference).environment(\.markdownImages, player.comparisonImages) }
                    }
                }
                theme.border.frame(height: 1)
                playback
            }
            theme.border.frame(width: 1)
            controls.frame(width: 300).background(theme.raised)
        }
        .font(.kit(size: 13)).foregroundStyle(theme.text).tint(theme.accent)
        .background(theme.surface)
        .frame(minWidth: 990, idealWidth: 1100, minHeight: 640, idealHeight: 700)
        .onAppear { player.replay() }
        .sheet(isPresented: $editing) { editor }
    }

    private var gallery: some View {
        @Bindable var player = player
        return HStack(spacing: 12) {
            Picker(selection: $player.example) {
                ForEach(StreamingExample.allCases, id: \.self) { example in
                    Text(example.rawValue).tag(example)
                }
            } label: {
                Label("Gallery", systemImage: "square.grid.2x2")
            }
            .pickerStyle(.menu).frame(maxWidth: 320)
            Button("Edit Markdown…", systemImage: "square.and.pencil") {
                markdown = player.source
                editing = true
            }
            Spacer(minLength: 0)
            Toggle(isOn: $comparing) {
                Label("Compare", systemImage: "rectangle.split.2x1")
            }
            .toggleStyle(.button).help("Show the final Markdown beside the preview")
        }
        .padding(.horizontal, 20).frame(height: 56)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Custom Markdown").font(.kit(size: 16, weight: .semibold))
                Spacer()
                Text("\(markdown.count) characters").monospacedDigit().foregroundStyle(theme.muted)
            }
            TextEditor(text: $markdown)
                .font(.kit(size: 13, design: .monospaced))
                .scrollContentBackground(.hidden)
                .autocorrectionDisabled()
                .focused($editorFocused)
                .accessibilityLabel("Markdown source")
                .padding(10).background(theme.surface)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.border))
            HStack {
                Spacer()
                Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                Button("Use Custom Markdown") {
                    player.useCustom(markdown)
                    editing = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 660, height: 480)
        .foregroundStyle(theme.text).background(theme.raised).tint(theme.accent)
        .onAppear { editorFocused = true }
    }

    private func pane<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        let gutter = comparing ? TranscriptLayout.gutter / 2 : TranscriptLayout.gutter
        let page = content()
        return VStack(alignment: .leading, spacing: 0) {
            if comparing {
                Text(title).font(.kit(size: 12, weight: .semibold)).foregroundStyle(theme.muted)
                    .padding(.horizontal, gutter).padding(.top, 16)
            }
            KitScrollView {
                page.frame(maxWidth: TranscriptLayout.columnWidth, alignment: .leading)
                    .padding(.horizontal, gutter).padding(.vertical, comparing ? 16 : 24)
                    .frame(maxWidth: .infinity)
            }
            .id(player.revision)
        }
        .frame(maxWidth: .infinity)
    }

    private var playback: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(player.status).font(.kit(size: 13, weight: .semibold))
                Text("\(player.delivered) delivered · \(player.visibleCount) visible")
                    .font(.kit(size: 12)).monospacedDigit().foregroundStyle(theme.muted)
                    .accessibilityLabel("\(player.delivered) characters delivered, \(player.visibleCount) visible")
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            Button { player.togglePause() } label: {
                Label(player.paused ? "Resume" : "Pause", systemImage: player.paused ? "play.fill" : "pause.fill")
                    .frame(width: 76)
            }
            .disabled(player.finished)
            Button("Step", systemImage: "forward.frame") { player.step() }
                .disabled(player.finished).help("Advance one delivery")
            Button("Stop here") { player.interrupt() }
                .disabled(player.presentingHistory)
                .disabled(player.finished).help("Finish at the visible text and compare that fragment")
            Button("Skip to end") { player.skip() }.disabled(player.finished)
            Button("Replay", systemImage: "arrow.clockwise") { player.replay() }
                .keyboardShortcut("r", modifiers: .command)
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 20).frame(height: 64)
    }

    private var controls: some View {
        @Bindable var player = player
        return VStack(spacing: 0) {
            KitScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Toggle("Transcript", isOn: $player.transcript)
                    if player.example == .imagesHTML || player.example == .custom {
                        Picker("Image", selection: $player.imageMode) {
                            ForEach(StreamingPlayer.ImageMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    }
                    StreamingMetricsPanel(metrics: player.metrics, running: !player.finished && !player.paused)
                    theme.border.frame(height: 1)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Delivery").font(.kit(size: 13, weight: .semibold))
                        Picker("Delivery", selection: $player.settings.delivery) {
                            ForEach(StreamingDelivery.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .labelsHidden().pickerStyle(.segmented)
                    }
                    theme.border.frame(height: 1)
                    slider("Phrase interval", $player.settings.intervalMS, 40...400, 5, " ms")
                    slider("Target phrase size", $player.settings.phraseSize, 4...40, 1, " chars")
                    slider("Catch-up", $player.settings.acceleration, 0...20, 1, " chars/beat")
                        .help("Extra characters per beat when the preview falls behind")
                    theme.border.frame(height: 1)
                    slider("Fade duration", $player.settings.fadeMS, 0...1200, 20, " ms")
                    slider("Starting opacity", $player.settings.opacity, 0...100, 1, "%")
                    theme.border.frame(height: 1)
                    Toggle("Pulse placeholders", isOn: $player.settings.placeholderAnimated)
                    slider("Rich block fade", $player.settings.richFadeMS, 0...1000, 20, " ms")
                    if reduceMotion {
                        Text("Reduce Motion is on. The preview skips fades and pulses.")
                            .foregroundStyle(theme.muted)
                    }
                    if let error = player.saveError {
                        Text(error).foregroundStyle(theme.danger).textSelection(.enabled)
                    }
                }
                .padding(20)
            }
            theme.border.frame(height: 1)
            HStack {
                Button("Restore Defaults") { player.restoreDefaults() }
                Spacer()
                Button("Slower Preset") { player.slowerPreset() }
            }
            .padding(.horizontal, 20).frame(height: 56)
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>,
                        _ step: Double, _ unit: String) -> some View {
        let number = Int(value.wrappedValue.rounded())
        let readout = number == 0 && unit != "%" ? "Off" : "\(number)\(unit)"
        return VStack(spacing: 5) {
            HStack {
                Text(title)
                Spacer()
                Text(readout).monospacedDigit().foregroundStyle(theme.muted)
            }
            .accessibilityHidden(true)
            Slider(value: value, in: range, step: step) { Text(title) }
                .labelsHidden().accessibilityValue(Text(readout))
        }
    }
}
#endif
