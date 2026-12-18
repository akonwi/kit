import Foundation
import KitClient
import KitConversationUI

extension ToolCallRowModel {
    /// A Kit tool call's row.
    ///
    /// - Parameter chipFallback: The chip's text when the presentation has
    ///   none, such as the title of the session the call names.
    public init(_ tool: ToolActivity, presentation: ToolPresentation, chipFallback: String? = nil) {
        let status: Status = if tool.running { .running } else if tool.notRun == true { .notRun }
            else if tool.failed { .failed } else { .finished }
        var timing: Timing?
        if presentation.showsDuration, presentation.facts.isEmpty, let started = tool.startedAt {
            timing = Timing(started: started, finished: tool.finishedAt)
        }
        self.init(id: tool.id, title: presentation.title, icon: Self.icon(for: tool, presentation: presentation),
                  status: status, failed: tool.failed,
                  chip: (presentation.chip ?? chipFallback).map { Chip(text: $0, cutsHead: presentation.chipIsPath) },
                  facts: presentation.facts.map { Fact($0) }, expandable: presentation.expandable, timing: timing)
    }

    /// The icon of a finished call: its MCP server's or plugin's, a shell
    /// command's, or its tool's. A program run across MCP servers has the
    /// servers' icon.
    public static func icon(for tool: ToolActivity, presentation: ToolPresentation) -> ConversationIcon {
        if presentation.server != nil || presentation.programRun != nil { return .plugsConnected }
        if presentation.pluginTool != nil { return .plug }
        if tool.bashCommand != nil { return .terminalWindow }
        switch tool.name.lowercased() {
        case "peer_session": return .arrowsLeftRight
        case "create_session": return .plusSquare
        case "delete_session": return .trash
        case "show_image", "inspect_image": return .image
        case "read": return .file
        case "write": return .filePlus
        case "edit", "apply_patch": return .pencilSimple
        case "grep", "search": return .magnifyingGlass
        case "find", "glob": return .files
        case "ls", "change_cwd": return .folder
        case "activate_skill": return .sparkle
        case "subagent", "subagent_send", "subagent_post", "subagent_reply", "subagent_inspect", "subagent_inbox": return .robot
        case "edit_scratchpad": return .notePencil
        case "read_scratchpad": return .note
        case "confirm_from_user", "input_from_user", "select_from_user", "guided_questions": return .chatCircleDots
        default: return .wrench
        }
    }
}

extension ToolCallRowModel.Fact {
    init(_ fact: ToolFact) {
        let tone: Tone = switch fact.tone {
        case .muted: .muted
        case .text: .text
        case .success: .success
        case .danger: .danger
        }
        self.init(text: fact.text, tone: tone, monospaced: fact.monospaced)
    }
}

extension ToolCallRowModel {
    /// A background bash call's Start task row (ADR 0091), which follows the
    /// task it started rather than the call, which returned at once. Nil for
    /// any other call, and for one that couldn't start its task, which is an
    /// ordinary failed call.
    public static func startTask(_ tool: ToolActivity, task: BackgroundTaskRecord?, now: Date = Date()) -> ToolCallRowModel? {
        guard tool.name == "bash", !tool.failed, tool.notRun != true,
              let key = BackgroundTaskRecord.key(bashArguments: tool.arguments) else { return nil }
        let command = task?.command ?? BackgroundTaskRecord.command(bashArguments: tool.arguments)
        guard let task else {
            return ToolCallRowModel(id: tool.id, title: "Start task", icon: .terminalWindow,
                                    status: tool.running ? .running : .finished, chip: Chip(text: key), note: command)
        }
        var facts: [Fact] = []
        if !task.running {
            let ended = task.callFacts(now: now)
            for (index, text) in ended.enumerated() {
                let last = index == ended.count - 1 && ended.count > 1
                facts.append(Fact(text: text, tone: last ? .muted : tone(task.mark), monospaced: text.first?.isNumber == true || text.hasPrefix("exit") || text.hasPrefix("SIG")))
            }
        }
        return ToolCallRowModel(id: tool.id, title: "Start task", icon: .terminalWindow, status: status(task.mark),
                                failed: task.mark == .failed || task.mark == .timedOut, chip: Chip(text: key), note: command,
                                facts: facts, timing: task.running ? task.started.map { Timing(started: $0, clock: true) } : nil)
    }

    /// A task_result row: how a background task ended, shaped like a tool
    /// call but standing alone, since the model didn't make it.
    public init(taskResult task: BackgroundTaskRecord, id: String, now: Date = Date()) {
        let ended = task.resultFacts(now: now)
        let facts = ended.enumerated().map { index, text in
            let last = index == ended.count - 1 && ended.count > 1
            let failure = task.mark == .failed && !last
            return Fact(text: text, tone: failure ? .danger : .muted, monospaced: text.first?.isNumber == true || text.hasPrefix("exit") || text.hasPrefix("SIG"))
        }
        self.init(id: id, title: task.resultTitle, icon: .check, status: Self.status(task.mark),
                  failed: task.mark == .failed || task.mark == .timedOut, chip: Chip(text: task.key), note: task.command,
                  facts: facts, titleTone: task.mark == .stopped ? .muted : nil)
    }

    private static func status(_ mark: BackgroundTaskRecord.Mark) -> Status {
        switch mark {
        case .running: .running
        case .succeeded: .finished
        case .failed: .failed
        case .timedOut: .timedOut
        case .stopped: .stopped
        }
    }

    private static func tone(_ mark: BackgroundTaskRecord.Mark) -> Fact.Tone {
        switch mark {
        case .failed, .timedOut: .danger
        default: .muted
        }
    }
}
