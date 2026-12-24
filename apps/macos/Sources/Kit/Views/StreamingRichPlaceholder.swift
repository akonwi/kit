import SwiftUI

struct StreamingRichPlaceholder: View {
    let label: String
    let animated: Bool

    var body: some View {
        FenceCard(label: label, copy: "") {
            StreamingRichSkeleton(animated: animated)
        }
        .disabled(true)
    }
}

struct StreamingRichSkeleton: View {
    let animated: Bool
    @Environment(\.mica) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if animated && !reduceMotion {
                PhaseAnimator([false, true]) { phase in
                    rows.opacity(phase ? 0.28 : 0.14)
                } animation: { _ in .easeInOut(duration: 1.1) }
            } else {
                rows.opacity(0.21)
            }
        }
        .foregroundStyle(theme.muted)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: MermaidBlock.pendingHeight, alignment: .leading)
        .accessibilityHidden(true)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 7) {
            Capsule().frame(maxWidth: 180).frame(height: 6)
            Capsule().frame(maxWidth: 260).frame(height: 6)
            Capsule().frame(maxWidth: 130).frame(height: 6)
        }
    }
}

extension EnvironmentValues {
    @Entry var streamingPulse: Bool? = nil
    @Entry var streamingRichFade: Double = 0
}

struct StreamingRichReveal: ViewModifier {
    @Environment(\.streamingRichFade) private var duration
    @State private var appeared = false

    func body(content: Content) -> some View {
        if duration > 0 {
            content.opacity(appeared ? 1 : 0)
                .animation(.easeOut(duration: duration), value: appeared)
                .onAppear { appeared = true }
        } else {
            content
        }
    }
}
