import SwiftUI

/// The prompts queued behind a running turn, as a composer's tray shows them.
/// The app's server acts on the queue as a whole, so the tray shows previews
/// and changes it only through its header's actions.
public struct QueuedPrompts: Equatable, Sendable {
    /// How many prompts are queued.
    public var count: Int
    /// The first queued prompts' text, in order.
    public var previews: [String]
    /// Why the first queued prompt couldn't start, while the queue is held.
    public var heldReason: String?

    public init(count: Int, previews: [String], heldReason: String? = nil) {
        self.count = count
        self.previews = previews
        self.heldReason = heldReason
    }
}

/// The queued prompts, joined to the top of the composer on the Mac and a
/// glass card on iOS: a header with the count and Edit, Clear, and Send now,
/// a few previews, and why a held queue couldn't start.
public struct QueuedPromptsTray: View {
    @Environment(\.conversationTheme) private var theme
    let queue: QueuedPrompts
    let error: String?
    let enabled: Bool
    let running: Bool
    let edit: () -> Void
    let clear: () -> Void
    let sendNow: () -> Void
    let joined: Bool

    /// - Parameters:
    ///   - queue: What's queued.
    ///   - error: Why the last change to the queue failed.
    ///   - enabled: Whether Edit, Clear, and Send now can act.
    ///   - running: Whether a turn runs, which Send now steers.
    ///   - edit: Moves the queued prompts back into the composer.
    ///   - clear: Removes the queued prompts.
    ///   - sendNow: Steers the running turn with the queued prompts.
    ///   - joined: On the Mac, whether the composer sits below, continuing
    ///     the tray's border; a free-standing tray rounds all four corners.
    public init(queue: QueuedPrompts, error: String? = nil, enabled: Bool = true, running: Bool = false,
                edit: @escaping () -> Void = {}, clear: @escaping () -> Void = {},
                sendNow: @escaping () -> Void = {}, joined: Bool = true) {
        self.queue = queue
        self.error = error
        self.enabled = enabled
        self.running = running
        self.edit = edit
        self.clear = clear
        self.sendNow = sendNow
        self.joined = joined
    }

    /// The tray shows this many previews, then counts the rest.
    public static let visibleRows = 3

    /// The previews shown, and how many queued prompts they leave out.
    public static func rows(_ queue: QueuedPrompts) -> (previews: [String], more: Int) {
        let previews = Array(queue.previews.prefix(visibleRows))
        return (previews, max(0, queue.count - previews.count))
    }

    /// The header's count, which says when the queue is held.
    public static func title(_ queue: QueuedPrompts) -> String {
        String(queue.count) + (queue.heldReason == nil ? " queued" : " held")
    }

    /// Why a held queue's first prompt couldn't start.
    public static func failure(_ queue: QueuedPrompts) -> String? {
        #if os(macOS)
        queue.heldReason.map { "Couldn't start: " + $0 }
        #else
        queue.heldReason.map { "Couldn’t start: " + $0 }
        #endif
    }

    /// Whether Send now can act. It steers the running turn, so it needs
    /// one; on iOS a held queue can't be sent either.
    public static func canSendNow(_ queue: QueuedPrompts, enabled: Bool, running: Bool) -> Bool {
        #if os(macOS)
        enabled && running
        #else
        enabled && running && queue.heldReason == nil
        #endif
    }

    public var body: some View {
        #if os(macOS)
        desk
        #else
        phone
        #endif
    }

    #if os(macOS)
    private var desk: some View {
        let rows = Self.rows(queue)
        return VStack(spacing: 0) {
            header
            if let failure = Self.failure(queue) {
                rule
                Text(failure).font(theme.font(size: 12)).foregroundStyle(theme.danger)
                    .lineLimit(2).help(failure)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            }
            ForEach(Array(rows.previews.enumerated()), id: \.offset) { index, preview in
                rule
                HStack(spacing: 10) {
                    Text(String(index + 1)).font(theme.font(size: 11, design: .monospaced))
                        .foregroundStyle(theme.strongBorder).frame(width: 10, alignment: .leading)
                    Text(preview).font(theme.font(size: 12)).foregroundStyle(theme.text)
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12).frame(height: 26)
                .accessibilityElement(children: .combine)
            }
            if rows.more > 0 {
                rule
                Text(String(rows.more) + " more").font(theme.font(size: 12)).foregroundStyle(theme.muted)
                    .padding(.leading, 32).padding(.trailing, 12)
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            }
            if let error {
                rule
                Text(error).font(theme.font(size: 12)).foregroundStyle(theme.danger)
                    .lineLimit(2).help(error)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            }
        }
        .background(theme.panel, in: shape)
        .overlay(shape.strokeBorder(theme.border))
    }

    private var header: some View {
        HStack(spacing: 8) {
            ConversationIconView(.stack, size: 12).foregroundStyle(theme.muted)
            Text(Self.title(queue)).font(theme.font(size: 12)).foregroundStyle(theme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                Button("Edit", action: edit).buttonStyle(TrayButtonStyle())
                    .help("Move the queued messages back into the composer")
                Button("Clear", action: clear).buttonStyle(TrayButtonStyle())
                    .help("Remove the queued messages")
                Button("Send now", action: sendNow).buttonStyle(TrayButtonStyle(bordered: true))
                    .help("Steer the running turn with the queued messages")
                    .disabled(!Self.canSendNow(queue, enabled: true, running: running))
            }
            .disabled(!enabled)
        }
        .padding(.leading, 12).padding(.trailing, 6).frame(height: 30)
    }

    private var rule: some View { Rectangle().fill(theme.border).frame(height: 1) }

    /// Square at the bottom when joined, where the composer's border continues it.
    private var shape: UnevenRoundedRectangle {
        let bottom: CGFloat = joined ? 0 : 4
        return UnevenRoundedRectangle(topLeadingRadius: 4, bottomLeadingRadius: bottom,
                                      bottomTrailingRadius: bottom, topTrailingRadius: 4)
    }
    #else
    private var phone: some View {
        let rows = Self.rows(queue)
        return VStack(spacing: 0) {
            phoneHeader
            if let failure = Self.failure(queue) {
                phoneRule
                line(failure, color: theme.danger)
            }
            ForEach(Array(rows.previews.enumerated()), id: \.offset) { index, preview in
                phoneRule
                HStack(spacing: 10) {
                    Text("\(index + 1)")
                        .font(theme.font(size: 12, design: .monospaced))
                        .foregroundStyle(theme.strongBorder)
                        .frame(width: 10, alignment: .leading)
                    Text(preview)
                        .font(theme.font(size: 15))
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 16)
                .frame(height: 34)
                .accessibilityElement(children: .combine)
            }
            if rows.more > 0 {
                phoneRule
                Text("\(rows.more) more")
                    .font(theme.font(size: 15))
                    .foregroundStyle(theme.muted)
                    .padding(.leading, 36)
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            }
            if let error {
                phoneRule
                line(error, color: theme.danger)
            }
        }
        .padding(.vertical, 4)
        .conversationGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queued-tray")
    }

    private var phoneHeader: some View {
        let sendNowEnabled = Self.canSendNow(queue, enabled: enabled, running: running)
        return HStack(spacing: 12) {
            Text(Self.title(queue))
                .font(theme.font(size: 14))
                .foregroundStyle(theme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                Button("Edit", action: edit)
                    .font(theme.font(size: 15))
                    .foregroundStyle(theme.accent)
                Button("Clear", action: clear)
                    .font(theme.font(size: 15))
                    .foregroundStyle(theme.accent)
            }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.5)
            Button(action: sendNow) {
                Text("Send now")
                    .font(theme.font(size: 14, weight: .semibold))
                    .foregroundStyle(sendNowEnabled ? theme.surface : theme.surface.opacity(0.9))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(sendNowEnabled ? theme.text : theme.border, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!sendNowEnabled)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 40)
    }

    private var phoneRule: some View {
        Rectangle().fill(theme.border).frame(height: 0.5)
    }

    private func line(_ text: String, color: Color) -> some View {
        Text(text)
            .font(theme.font(size: 14))
            .foregroundStyle(color)
            .lineLimit(2)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
    }
    #endif
}
