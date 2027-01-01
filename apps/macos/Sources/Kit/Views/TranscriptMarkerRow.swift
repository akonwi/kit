import KitPresentation
import KitTranscript
import SwiftUI

/// A one-line timeline event in the tool-row lane: a muted icon, muted words,
/// and the subject. Compaction opens like a tool row, with the summary in a
/// well, and so does an update to several MCP resources, with their URIs.
struct TranscriptMarkerRow: View {
    @Environment(\.mica) private var theme
    @Environment(\.transcriptSessionLink) private var sessionLink
    let marker: TranscriptMarker
    @Bindable var state: ToolDrawerState
    var onExpand: () -> Void = {}
    @State private var hovering = false
    @State private var contentHeight: CGFloat = 1

    var body: some View {
        switch marker {
        case .compaction(let summary): compaction(summary)
        case .fork(let session): fork(session)
        case .workingDirectory(let path, let previous): workingDirectory(path, previous: previous)
        case let .turnEnded(end, message): TranscriptTurnEndRow(end: end, message: message)
        case let .resourcesUpdated(server, uris, more):
            if uris.count == 1, more == 0 {
                resourceUpdated(server: server, uri: uris[0])
            } else {
                resourcesUpdated(server: server, uris: uris, more: more)
            }
        case .subagentOutcomes(let outcomes):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(outcomes.enumerated()), id: \.offset) { _, outcome in outcomeLine(outcome) }
            }
        }
    }

    /// How a subagent's task or a request to it ended: a quiet line whose
    /// icon alone marks a failure, with the first line of the result or the
    /// error after it.
    private func outcomeLine(_ outcome: SubagentOutcome) -> some View {
        let detail = SubagentOutcomeDetail(outcome)
        return line(icon: Self.icon(outcome.tone), iconColor: outcome.tone == .failed ? theme.danger : theme.muted) {
            Text(outcome.title).foregroundStyle(theme.muted).lineLimit(1).fixedSize()
            if let detail {
                Text("·").foregroundStyle(theme.muted).fixedSize()
                Group {
                    if let markdown = detail.markdown {
                        MarkdownInline(value: markdown, expandsVertically: false, size: 12, color: NSColor(theme.muted),
                                       singleLine: true)
                    } else {
                        Text(detail.line)
                    }
                }
                .foregroundStyle(theme.muted)
                .lineLimit(1).truncationMode(.tail).textSelection(.enabled)
                .help(detail.source)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: detail?.hasLinks == true ? .contain : .combine)
    }

    static func icon(_ tone: SubagentOutcome.Tone) -> Icon {
        switch tone {
        case .done: .check
        case .failed: .warningCircle
        case .stopped: .prohibit
        }
    }

    private func resourceUpdated(server: String, uri: String) -> some View {
        line(icon: .arrowClockwise) {
            Text("\(server) updated").foregroundStyle(theme.muted).fixedSize()
            Text(uri)
                .font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.text)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .help(uri)
            Spacer(minLength: 0)
        }
    }

    private func resourcesUpdated(server: String, uris: [String], more: Int) -> some View {
        let open = state.expanded ?? false
        let count = uris.count + more
        return VStack(alignment: .leading, spacing: 0) {
            line(icon: .arrowClockwise, iconColor: open ? theme.text : theme.muted) {
                Text("\(server) updated").foregroundStyle(open ? theme.text : theme.muted).lineLimit(1)
                Text("\(count) resources").foregroundStyle(theme.text).fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
                IconView(open ? .caretDown : .caretRight, size: 10)
                    .foregroundStyle(open ? theme.text : theme.muted).frame(width: 10)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture { toggle(open) }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(server) updated \(count) resources")
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityHint("Show the resources that changed")
            .accessibilityAction { toggle(open) }
            if open {
                Rule()
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(uris.enumerated()), id: \.offset) { _, uri in
                        Text(uri).font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.text)
                            .lineLimit(1).truncationMode(.middle).help(uri)
                    }
                    if more > 0 {
                        Text("and \(more) more").font(.kit(size: 11)).foregroundStyle(theme.muted)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, ToolCallDetail.inset).padding(.trailing, 12)
                .padding(.top, 8).padding(.bottom, 10)
            }
        }
        .background {
            if open {
                RoundedRectangle(cornerRadius: 4).fill(theme.raised)
            } else if hovering {
                RoundedRectangle(cornerRadius: 4).fill(theme.hover)
            }
        }
        .overlay {
            if open { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func compaction(_ summary: String) -> some View {
        let open = state.expanded ?? false
        return VStack(alignment: .leading, spacing: 0) {
            line(icon: .arrowsInLineVertical, iconColor: open ? theme.text : theme.muted) {
                Text("Context compacted").foregroundStyle(open ? theme.text : theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                IconView(open ? .caretDown : .caretRight, size: 10)
                    .foregroundStyle(open ? theme.text : theme.muted).frame(width: 10)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture { toggle(open) }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Context compacted")
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityHint("Show the summary that replaced earlier context")
            .accessibilityAction { toggle(open) }
            if open {
                Rule()
                KitScrollView(.vertical) {
                    MarkdownView(source: summary, size: 12, compactHeadings: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, ToolCallDetail.inset).padding(.trailing, 16)
                        .padding(.top, 8).padding(.bottom, 10)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(height: min(max(1, contentHeight), ToolCallDetail.maximumHeight))
                .background(MessageCopyRegion(markdown: summary))
            }
        }
        .background {
            if open {
                RoundedRectangle(cornerRadius: 4).fill(theme.raised)
            } else if hovering {
                RoundedRectangle(cornerRadius: 4).fill(theme.hover)
            }
        }
        .overlay {
            if open { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func toggle(_ open: Bool) {
        state.expanded = !open
        if !open { onExpand() }
    }

    @ViewBuilder private func fork(_ session: String) -> some View {
        let title = sessionLink?.title(session)
        line(icon: .gitFork) {
            Text("Forked into").foregroundStyle(theme.muted).fixedSize()
            if let sessionLink {
                Button { sessionLink.open(session) } label: {
                    Text(title ?? "another session").foregroundStyle(theme.text)
                        .underline(hovering).lineLimit(1)
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .pointerStyle(TranscriptClickable.forkedSession.pointerStyle)
                .help("Open the fork")
                .accessibilityHint("Opens the forked session")
            } else {
                Text(title ?? "another session").foregroundStyle(theme.text).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private func workingDirectory(_ path: String, previous: String?) -> some View {
        line(icon: .folderSimple) {
            Text("Working directory changed to").foregroundStyle(theme.muted).fixedSize()
            Text(WorkspaceLocation.homeRelative(path))
                .font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.text)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .help(previous.map { "Was " + WorkspaceLocation.homeRelative($0) } ?? path)
            Spacer(minLength: 0)
        }
    }

    private func line<Content: View>(icon: Icon, iconColor: Color? = nil, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            IconView(icon).foregroundStyle(iconColor ?? theme.muted).frame(width: 16)
            HStack(spacing: 6) { content() }
        }
        .font(.kit(size: 12))
        .frame(height: 28)
        .padding(.horizontal, 8)
    }
}

/// The Mac marker previews only one source line; the tooltip retains the
/// entire detail. Failure reasons and non-prose Markdown stay literal.
struct SubagentOutcomeDetail {
    let source: String
    let line: String
    let markdown: AttributedString?

    var hasLinks: Bool { markdown?.runs.contains { $0.link != nil } == true }

    @MainActor init?(_ outcome: SubagentOutcome) {
        guard let source = outcome.detail else { return nil }
        let first = source.drop(while: \.isNewline).prefix(while: { !$0.isNewline })
        guard !first.isEmpty else { return nil }
        self.source = source
        line = String(first)
        if outcome.reason == nil,
           case .paragraph(let value)? = MarkdownContentCache.kit.content(for: line).blocks.first {
            markdown = value
        } else {
            markdown = nil
        }
    }
}

/// Closes a turn that didn't complete: a marker-lane line naming how it
/// ended, then the server's reason, selectable and wrapped beneath it.
struct TranscriptTurnEndRow: View {
    @Environment(\.mica) private var theme
    let end: TranscriptMarker.TurnEnd
    let message: String

    static let textInset: CGFloat = 34

    var title: String {
        switch end {
        case .failed: "Turn failed"
        case .stopped: "Turn stopped"
        case .interrupted: "Turn interrupted"
        }
    }

    var body: some View {
        let stopped = end == .stopped
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                IconView(stopped ? .prohibit : .warningCircle)
                    .foregroundStyle(stopped ? theme.muted : theme.danger).frame(width: 16)
                Text(title).foregroundStyle(stopped ? theme.muted : theme.danger)
            }
            .frame(height: 28)
            Text(message)
                .foregroundStyle(stopped ? theme.muted : theme.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Self.textInset - 8)
                .padding(.bottom, 6)
        }
        .font(.kit(size: 12))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MessageCopyRegion(markdown: message))
        .accessibilityElement(children: .combine)
    }
}

/// A request or reply from another subagent, in the receiving subagent's pane.
struct SubagentInboxRow: View {
    @Environment(\.mica) private var theme
    let message: SubagentInboxMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                IconView(message.failed ? .warningCircle : .robot)
                    .foregroundStyle(message.failed ? theme.danger : theme.muted)
                HStack(spacing: 4) {
                    Text(label).foregroundStyle(theme.muted)
                    if let from = message.from { Text(from).foregroundStyle(theme.text) }
                    if message.failed { Text("failed").foregroundStyle(theme.muted) }
                }
                .lineLimit(1)
            }
            .font(.kit(size: 12))
            .frame(height: 16)
            .accessibilityElement(children: .combine)
            if message.failed {
                Text(message.text).font(.kit(size: 14)).foregroundStyle(theme.danger).textSelection(.enabled)
            } else {
                MarkdownView(source: message.text)
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) }
        .background(MessageCopyRegion(markdown: message.text))
    }

    private var label: String {
        if message.failed { return message.from == nil ? "Request" : "Request to" }
        switch message.kind {
        case .request: return message.from == nil ? "Request from another subagent" : "Request from"
        case .reply: return message.from == nil ? "Reply from another subagent" : "Reply from"
        }
    }
}

/// A message another session, the parent, or a sibling subagent sent to
/// this one: a card titled with the sender and the full message as Markdown.
/// A session sender's name opens its session; an agent's is plain.
struct PeerMessageRow: View {
    @Environment(\.mica) private var theme
    @Environment(\.transcriptSessionLink) private var sessionLink
    let sender: String
    /// The sending session, when a session sent the message.
    let senderSessionID: String?
    let text: String
    @State private var hovering = false

    init(message: PeerMessage) {
        sender = message.sender
        senderSessionID = message.senderSessionID
        text = message.text
    }

    init(message: SubagentMessage) {
        sender = message.sender
        senderSessionID = nil
        text = message.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                IconView(.arrowsLeftRight).foregroundStyle(theme.muted)
                HStack(spacing: 4) {
                    Text("Message from").foregroundStyle(theme.muted).fixedSize()
                    senderLabel
                }
                .lineLimit(1)
            }
            .font(.kit(size: 12))
            .frame(height: 16)
            MarkdownView(source: text)
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) }
        .background(MessageCopyRegion(markdown: text))
    }

    @ViewBuilder private var senderLabel: some View {
        if let sessionLink, let senderSessionID {
            Button { sessionLink.open(senderSessionID) } label: {
                Text(sender).foregroundStyle(theme.accent).underline(hovering).truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .pointerStyle(TranscriptClickable.peerSender.pointerStyle)
            .help("Open \(sender)")
            .accessibilityLabel("Message from \(sender)")
            .accessibilityHint("Opens the sending session")
        } else {
            Text(sender).foregroundStyle(theme.text).truncationMode(.middle)
        }
    }
}
