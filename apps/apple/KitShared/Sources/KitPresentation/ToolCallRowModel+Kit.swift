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
    /// command's, or its tool's.
    public static func icon(for tool: ToolActivity, presentation: ToolPresentation) -> ConversationIcon {
        if presentation.server != nil { return .plugsConnected }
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
