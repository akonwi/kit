import SwiftUI

/// What a composer's main button does with one tap.
public enum ComposerAction: Equatable, Sendable {
    /// Sends the draft, or queues it behind a running turn.
    case send(enabled: Bool)
    /// Stops what's running.
    case stop(enabled: Bool)
    /// Waiting on the server: a send whose answer hasn't come, or a stop
    /// whose run hasn't ended.
    case waiting

    /// Whether a tap can act. Waiting shows as enabled, with a spinner.
    public var enabled: Bool {
        switch self {
        case .send(let enabled), .stop(let enabled): enabled
        case .waiting: true
        }
    }

    /// What the button says to accessibility when the app doesn't say more.
    public var label: String {
        switch self {
        case .send: "Send"
        case .stop: "Stop"
        case .waiting: "Waiting for the server"
        }
    }
}

/// A composer's Send or Stop button: a square on the Mac, a circle on iOS.
public struct ComposerActionButton: View {
    let action: ComposerAction
    let label: String
    let help: String?
    let send: () -> Void
    let stop: () -> Void

    /// - Parameters:
    ///   - label: What the button says to accessibility, such as what Stop
    ///     stops. Without it, the action's own label.
    ///   - help: On the Mac, the tooltip.
    public init(action: ComposerAction, label: String? = nil, help: String? = nil,
                send: @escaping () -> Void, stop: @escaping () -> Void) {
        self.action = action
        self.label = label ?? action.label
        self.help = help
        self.send = send
        self.stop = stop
    }

    public var body: some View {
        #if os(macOS)
        Button(action: perform) {
            ComposerActionFace(action: action)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(help ?? "")
        .disabled(!action.enabled)
        #else
        Button(action: perform) {
            ComposerActionFace(action: action)
        }
        .buttonStyle(.plain)
        .disabled(!action.enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier("composer-action")
        #endif
    }

    private func perform() {
        switch action {
        case .send: send()
        case .stop: stop()
        case .waiting: break
        }
    }
}

/// How Send, Stop, or the server's spinner looks: the Mac's text-coloured
/// square with an arrow or a stop glyph, or iOS's circle.
public struct ComposerActionFace: View {
    @Environment(\.conversationTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let action: ComposerAction

    public init(action: ComposerAction) { self.action = action }

    public var body: some View {
        #if os(macOS)
        ConversationIconView(isSend ? .arrowUp : .stop, size: 12)
            .frame(width: 26, height: 26)
            .foregroundStyle(theme.surface)
            .background(theme.text, in: RoundedRectangle(cornerRadius: 3))
        #else
        let enabled = action.enabled
        ZStack {
            Circle().fill(enabled ? theme.text : theme.border)
            switch action {
            case .send:
                Image(systemName: "arrow.up")
                    .font(theme.font(size: 16, weight: .bold))
                    .foregroundStyle(enabled ? theme.surface : disabledGlyph)
            case .stop:
                RoundedRectangle(cornerRadius: 2)
                    .fill(enabled ? theme.surface : disabledGlyph)
                    .frame(width: 12, height: 12)
            case .waiting:
                ProgressView()
                    .controlSize(.small)
                    .tint(theme.surface)
            }
        }
        .frame(width: 40, height: 40)
        #endif
    }

    #if os(macOS)
    private var isSend: Bool {
        if case .send = action { return true }
        return false
    }
    #endif

    #if os(iOS)
    /// A grey button's glyph: the surface in light, white at 35% in dark.
    private var disabledGlyph: Color {
        colorScheme == .dark ? .white.opacity(0.35) : theme.surface
    }
    #endif
}
