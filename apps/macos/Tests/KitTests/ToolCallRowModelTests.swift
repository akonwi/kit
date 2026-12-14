import Foundation
import KitConversationUI
import KitPresentation
import Testing
@testable import Kit

/// A Kit tool call becomes the row both apps draw: its status, icon, chip,
/// facts, and times.
struct ToolCallRowModelTests {
    private func tool(_ name: String, _ arguments: String? = nil, output: String = "", details: String? = nil,
                      failed: Bool = false, status: String? = "Completed", notRun: Bool? = nil,
                      startedAt: Date? = nil, finishedAt: Date? = nil) -> ToolActivity {
        ToolActivity(id: "call", name: name, summary: "", output: output, arguments: arguments, failed: failed,
                     status: status, details: details, startedAt: startedAt, finishedAt: finishedAt, notRun: notRun)
    }

    private func row(_ tool: ToolActivity, chipFallback: String? = nil) -> ToolCallRowModel {
        ToolCallRowModel(tool, presentation: ToolPresentation(tool), chipFallback: chipFallback)
    }

    @Test func aRunningCallShowsRunningThenNotRunThenFailed() {
        #expect(row(tool("read", status: "Running…", notRun: true)).status == .running)
        #expect(row(tool("read", failed: true, notRun: true)).status == .notRun)
        #expect(row(tool("read", failed: true)).status == .failed)
        #expect(row(tool("read")).status == .finished)
    }

    /// A batch's header counts every failed call, whatever its row shows.
    @Test func aFailedCallCountsAsFailedEvenWhenNotRun() {
        #expect(row(tool("read", failed: true, notRun: true)).failed)
        #expect(row(tool("read", failed: true, status: "Running…")).failed)
        #expect(!row(tool("read", notRun: true)).failed)
    }

    @Test(arguments: [
        ("bash", #"{"command":"ls"}"#, ConversationIcon.terminalWindow),
        ("peer_session", nil, .arrowsLeftRight), ("create_session", nil, .plusSquare), ("delete_session", nil, .trash),
        ("show_image", nil, .image), ("inspect_image", nil, .image), ("read", nil, .file), ("write", nil, .filePlus),
        ("edit", nil, .pencilSimple), ("apply_patch", nil, .pencilSimple), ("grep", nil, .magnifyingGlass),
        ("search", nil, .magnifyingGlass), ("find", nil, .files), ("glob", nil, .files), ("ls", nil, .folder),
        ("change_cwd", nil, .folder), ("activate_skill", nil, .sparkle), ("subagent", nil, .robot),
        ("subagent_post", nil, .robot), ("edit_scratchpad", nil, .notePencil), ("read_scratchpad", nil, .note),
        ("confirm_from_user", nil, .chatCircleDots), ("guided_questions", nil, .chatCircleDots), ("unknown", nil, .wrench),
    ] as [(String, String?, ConversationIcon)])
    func eachToolHasItsIcon(name: String, arguments: String?, icon: ConversationIcon) {
        #expect(row(tool(name, arguments)).icon == icon)
    }

    @Test func theChipIsThePresentationsOrElseTheFallback() {
        let write = row(tool("write", #"{"path":"/src/a.go","content":"x"}"#), chipFallback: "ignored")
        #expect(write.chip == ToolCallRowModel.Chip(text: "/src/a.go", cutsHead: true))
        // A message names its recipient only through the app's fallback, such as its title.
        let send = #"{"action":"send","sessionId":"session_0123456789abcdef0123456789abcdef","message":"hi"}"#
        #expect(row(tool("peer_session", send), chipFallback: "Building Kit").chip
            == ToolCallRowModel.Chip(text: "Building Kit", cutsHead: false))
        #expect(row(tool("peer_session", send)).chip == nil)
    }

    @Test func factsKeepTheirToneAndFace() {
        let edit = row(tool("edit", #"{"path":"a.go","edits":[{"oldText":"a\nb","newText":"a\nc\nd"}]}"#))
        #expect(edit.facts == [ToolCallRowModel.Fact(text: "+2", tone: .success), ToolCallRowModel.Fact(text: "−1", tone: .danger)])
        #expect(edit.expandable)
    }

    /// Only a call that shows how long it ran, and has no facts, carries its times.
    @Test func timesGoWithACommandThatHasNoFacts() {
        let started = Date(timeIntervalSinceReferenceDate: 100), finished = Date(timeIntervalSinceReferenceDate: 172)
        let command = #"{"command":"go test ./..."}"#
        #expect(row(tool("bash", command, details: #"{"exitCode":0}"#, startedAt: started, finishedAt: finished)).timing
            == ToolCallRowModel.Timing(started: started, finished: finished))
        #expect(row(tool("bash", command, details: #"{"exitCode":1}"#, failed: true, startedAt: started)).timing == nil)
        #expect(row(tool("read", #"{"path":"a.go"}"#, startedAt: started, finishedAt: finished)).timing == nil)
        #expect(row(tool("bash", command)).timing == nil)
    }
}
