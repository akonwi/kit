import SwiftUI

/// The fixed status lane on a session row or tab. The owner describes the
/// session to VoiceOver, including whose activity a folded row is showing.
public struct MicaSessionMark: View {
    public enum Kind: String, Sendable {
        case idle, working, waiting, stale
    }

    @Environment(\.conversationTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    private let kind: Kind

    public init(_ kind: Kind) { self.kind = kind }

    public var body: some View {
        #if os(macOS)
        Color.clear.frame(width: 18, height: 18).overlay { mark }.accessibilityHidden(true)
        #else
        Color.clear.frame(width: 20, height: 22).overlay { mark }.accessibilityHidden(true)
        #endif
    }

    @ViewBuilder private var mark: some View {
        switch kind {
        case .idle: EmptyView()
        case .stale:
            Circle().strokeBorder(theme.strongBorder, lineWidth: 1.5).frame(width: 10, height: 10)
        case .working:
            #if os(macOS)
            MicaSpinner(size: 12).foregroundStyle(theme.muted)
            #else
            MicaSpinner(size: 16).foregroundStyle(theme.accent)
            #endif
        case .waiting:
            let dark = theme.dark ?? (scheme == .dark)
            #if os(macOS)
            Text("?").font(theme.font(size: 12, weight: .semibold))
                .foregroundStyle(theme.warning)
                .frame(width: 19, height: 18)
                .background(Self.warningWash(dark: dark), in: Capsule())
            #else
            Text("?").font(theme.font(size: 12, weight: .bold))
                .foregroundStyle(Color(.sRGB, red: 33/255, green: 18/255, blue: 10/255))
                .frame(width: 18, height: 18)
                .background(MicaWaitingDot.fill(dark: dark), in: Circle())
            #endif
        }
    }

    #if os(macOS)
    /// The subdued fill of Mica's warning badge, behind warning text.
    private static func warningWash(dark: Bool) -> Color {
        dark ? Color(.sRGB, red: 62/255, green: 27/255, blue: 7/255)
             : Color(.sRGB, red: 1, green: 230/255, blue: 213/255)
    }
    #endif
}

private struct MicaSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let size: CGFloat

    @State private var spinning = false

    var body: some View {
        Circle().trim(from: 0, to: 0.75)
            .stroke(style: StrokeStyle(lineWidth: size / 8, lineCap: .round))
            .rotationEffect(.degrees(spinning ? 270 : -90))
            .animation(spinning ? .linear(duration: 1).repeatForever(autoreverses: false) : nil, value: spinning)
            .padding(size / 12)
            .frame(width: size, height: size)
            .onChange(of: reduceMotion, initial: true) { _, reduced in spinning = !reduced }
            .onDisappear { spinning = false }
    }
}
