import AppKit
import KitConversationUI
import KitPresentation
import KitTranscript
import SwiftUI

/// What tool rows need from the session around them: the working directory
/// that names workspace files, and the MCP servers whose tools are titled
/// after them.
struct TranscriptToolContext: Equatable, Sendable {
    var cwd: String?
    var servers: [String] = []
}
private struct TranscriptToolContextKey: EnvironmentKey {
    static let defaultValue = TranscriptToolContext()
}
extension EnvironmentValues {
    var transcriptToolContext: TranscriptToolContext {
        get { self[TranscriptToolContextKey.self] }
        set { self[TranscriptToolContextKey.self] = newValue }
    }
}

/// One batch of tool calls, drawn by the shared ``ToolCallBatch``. Rows
/// share a title column as wide as the batch's longest title, within
/// bounds, as in the terminal client. A chip opens its file, agent,
/// scratchpad, or session; an opened row shows its detail well.
struct ToolActivityView: View {
    @Environment(\.transcriptToolContext) private var context
    @Environment(\.transcriptSessionLink) private var sessionLink
    @Environment(\.textCommentPane) private var pane
    let tools: [ToolActivity]
    let workspace: WorkspaceState
    @Bindable var state: ToolDrawerState
    var inProgress = false
    var onExpand: () -> Void = {}

    static let minimumTitleWidth: CGFloat = 64
    static let maximumTitleWidth: CGFloat = 180

    var body: some View {
        let presentations = tools.map { ToolPresentation($0, servers: context.servers) }
        let calls = Dictionary(zip(tools.map(\.id), zip(tools, presentations)), uniquingKeysWith: { first, _ in first })
        ToolCallBatch(
            rows: zip(tools, presentations).map { ToolCallRowModel($0, presentation: $1, chipFallback: sessionTitle($1)) },
            expanded: $state.expanded, selected: $state.selectedTool, live: inProgress,
            titleWidth: Self.titleWidth(presentations.map(\.title)), onExpand: onExpand,
            link: { row in calls[row.id].flatMap { link(for: $0.1, chip: row.chip?.text) } },
            preface: { row in
                if let thinking = calls[row.id]?.0.thinking, !thinking.isEmpty {
                    MarkdownView(source: thinking).padding(.leading, 34).padding(.vertical, 4)
                }
            },
            detail: { row in
                if let call = calls[row.id] {
                    ToolCallDetail(tool: call.0, workspace: workspace, presentation: call.1)
                        .background(CommentSourceRegion(source: .init(label: commentSource(row), scope: TextCommentSource.toolScope(call.0.id),
                                                                          pane: pane)))
                }
            })
    }

    /// The width of the title column shared by rows with these titles.
    @MainActor static func titleWidth(_ titles: [String]) -> CGFloat {
        let font = Typography.shared.font(size: 13, weight: .regular, mono: false)
        let widest = titles.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        return min(maximumTitleWidth, max(minimumTitleWidth, widest))
    }

    /// The chip of a call that names a session and nothing else, such as a
    /// message: the session's title, or its ID when the app doesn't know it.
    private func sessionTitle(_ presentation: ToolPresentation) -> String? {
        guard case .session(let id)? = presentation.link else { return nil }
        return sessionLink?.title(id) ?? id
    }

    /// What a comment on words in the tool's detail names as their source.
    private func commentSource(_ row: ToolCallRowModel) -> String {
        "Tool output · " + ([row.title] + (row.chip.map { [$0.text] } ?? [])).joined(separator: " ")
    }

    /// Opens what the chip names, or nil when it names nothing that opens.
    private func link(for presentation: ToolPresentation, chip: String?) -> ToolCallChipLink? {
        let open: @MainActor () -> Void
        switch presentation.link {
        case .file(let path)?:
            guard let pane = FilePaths.serverPane(for: path, cwd: context.cwd) else { return nil }
            open = { workspace.open(pane) }
        case .agent(let name)?: open = { workspace.open(.agent(name)) }
        case .scratchpad?: open = { workspace.open(.scratchpad) }
        case .session(let id)?:
            guard let sessionLink else { return nil }
            open = { sessionLink.open(id) }
        case nil: return nil
        }
        return ToolCallChipLink(label: "Open \(chip ?? "")", open: open)
    }
}

/// The row layout of a disclosed transcript item other than a tool call,
/// such as a plugin message: an icon in the indicator column, a title, an
/// optional status, and a muted one-line summary with a chevron.
struct DisclosureChipLabel: View {
    @Environment(\.mica) private var theme
    let icon: Icon
    let iconColor: Color
    let title: String
    var status: String? = nil
    let summary: String
    /// Monospaced summaries (paths, commands) truncate in the middle; prose
    /// summaries truncate at the end.
    var monospacedSummary = true
    let expanded: Bool
    let hovering: Bool

    var body: some View {
        let detail = expanded || hovering ? theme.text : theme.muted
        HStack(spacing: 9) {
            IconView(icon).frame(width: 16)
                .foregroundStyle(iconColor)
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(title).foregroundStyle(theme.text).fixedSize()
                if let status {
                    Text(status).font(.kit(size: 11)).foregroundStyle(theme.muted)
                }
                Text(summary)
                    .font(.kit(size: 11, design: monospacedSummary ? .monospaced : .default))
                    .lineLimit(1).truncationMode(monospacedSummary ? .middle : .tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(detail)
            }
            IconView(expanded ? .caretDown : .caretRight, size: 10)
                .foregroundStyle(detail)
                .padding(.leading, -1)
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}
