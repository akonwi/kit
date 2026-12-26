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

/// The shown session's background tasks (ADR 0091), and what their rows
/// do: open a key's Log tab, and stop a running task.
struct TranscriptTaskContext {
    var tasks: [BackgroundTaskRecord] = []
    var open: @MainActor (String) -> Void = { _ in }
    var stop: @MainActor (BackgroundTaskRecord) -> Void = { _ in }

    func task(_ id: String?) -> BackgroundTaskRecord? {
        guard let id else { return nil }
        return tasks.first { $0.id == id }
    }
}
private struct TranscriptTaskContextKey: EnvironmentKey {
    static let defaultValue = TranscriptTaskContext()
}
extension EnvironmentValues {
    var transcriptTaskContext: TranscriptTaskContext {
        get { self[TranscriptTaskContextKey.self] }
        set { self[TranscriptTaskContextKey.self] = newValue }
    }
}

/// A background task's outcome: one row shaped like a tool call, standing
/// alone between messages, whose key opens the task's Log tab.
struct TaskResultRow: View {
    @Environment(\.transcriptTaskContext) private var tasks
    let id: String
    let task: BackgroundTaskRecord
    @State private var expanded: Bool?
    @State private var selected: String?

    var body: some View {
        let key = task.key, open = tasks.open
        ToolCallBatch(rows: [ToolCallRowModel(taskResult: task, id: id)], expanded: $expanded, selected: $selected,
                      titleWidth: ToolActivityView.titleWidth([task.resultTitle]),
                      link: { _ in ToolCallChipLink(label: "Open \(key)’s log", open: { open(key) }) }) { _ in EmptyView() }
            .contextMenu {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(task.summary(), forType: .string)
                }
            }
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
    @Environment(\.transcriptTaskContext) private var taskContext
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
        // A background bash call's row follows the task it started.
        let started = Dictionary(tools.compactMap { tool -> (String, BackgroundTaskRecord?)? in
            guard BackgroundTaskRecord.key(bashArguments: tool.arguments) != nil else { return nil }
            return (tool.id, taskContext.task(BackgroundTaskRecord.startedID(details: tool.details)))
        }, uniquingKeysWith: { first, _ in first })
        let rows = zip(tools, presentations).map { tool, presentation -> ToolCallRowModel in
            if started.keys.contains(tool.id), let row = ToolCallRowModel.startTask(tool, task: started[tool.id] ?? nil) { return row }
            return ToolCallRowModel(tool, presentation: presentation, chipFallback: sessionTitle(presentation))
        }
        let tasks = taskContext
        ToolCallBatch(
            rows: rows,
            expanded: $state.expanded, selected: $state.selectedTool, live: inProgress,
            disclosure: state.disclosure(count: rows.count, live: inProgress),
            titleWidth: Self.titleWidth(rows.map(\.title)), onExpand: onExpand,
            link: { row in
                if started.keys.contains(row.id), row.title == "Start task", let key = row.chip?.text {
                    return ToolCallChipLink(label: "Open \(key)’s log") { tasks.open(key) }
                }
                return calls[row.id].flatMap { link(for: $0.1, chip: row.chip?.text) }
            },
            stop: { row in
                guard let task = started[row.id] ?? nil, task.running else { return nil }
                return ToolCallChipLink(label: "Stop \(task.key)") { tasks.stop(task) }
            },
            preface: { row in
                if let thinking = calls[row.id]?.0.thinking, !thinking.isEmpty {
                    ToolReasoning(source: thinking)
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

/// The model's reasoning before a tool call, above its row in the batch:
/// muted italic Markdown, as in the terminal client, lined up with the rows'
/// titles so it never reads as the assistant's reply.
struct ToolReasoning: View {
    @Environment(\.mica) private var theme
    let source: String

    var body: some View {
        MarkdownView(source: source)
            .environment(\.markdownTextStyle, MarkdownTextStyle(
                font: NSFontManager.shared.convert(Typography.shared.font(size: 14, weight: .regular, mono: false),
                                                  toHaveTrait: .italicFontMask),
                color: NSColor(theme.muted)))
            .padding(.leading, 34).padding(.vertical, 4)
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
