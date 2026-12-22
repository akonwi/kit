import SwiftUI

struct StreamingPlayground: View {
    @Environment(\.mica) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var player = StreamingPlayer()

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text(player.status).foregroundStyle(theme.muted).lineLimit(1)
                    Spacer()
                    Button("Skip to end") { player.skip() }.disabled(player.finished)
                    Button("Replay", systemImage: "arrow.clockwise") { player.replay() }
                        .keyboardShortcut("r", modifiers: .command)
                        .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 20).frame(height: 56)
                theme.border.frame(height: 1)
                KitScrollView {
                    Group {
                        if player.finished {
                            MarkdownView(source: player.source)
                        } else {
                            AssistantDraftRow(draft: player.draft)
                        }
                    }
                    .frame(maxWidth: TranscriptLayout.columnWidth, alignment: .leading)
                    .padding(.horizontal, TranscriptLayout.gutter).padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
                }
                .id(player.revision)
            }
            theme.border.frame(width: 1)
            controls.frame(width: 300).background(theme.raised)
        }
        .font(.kit(size: 13)).foregroundStyle(theme.text).tint(theme.accent)
        .background(theme.surface)
        .frame(minWidth: 850, idealWidth: 990, minHeight: 560, idealHeight: 640)
        .onAppear { player.replay() }
    }

    private var controls: some View {
        @Bindable var player = player
        return VStack(spacing: 0) {
            KitScrollView {
                VStack(alignment: .leading, spacing: 18) {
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
                    if reduceMotion {
                        Text("Reduce Motion is on. The preview skips fades.")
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
