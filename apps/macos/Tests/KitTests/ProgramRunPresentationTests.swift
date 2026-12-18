import Foundation
import KitConversationUI
import KitPresentation
import KitTranscript
import Testing
@testable import Kit

/// The rows and wells of JavaScript programs run across MCP servers
/// (ADR 0094).
struct ProgramRunPresentationTests {
    private static let program = #"{"code":"\nconst page = await storage.list_buckets({})\nreturn page.items[0].name\n"}"#
    private static let storage = #"{"namespace":"storage","tool":"list_buckets","args":{},"ok":true,"bytes":3621}"#
    private static let teams = #"{"namespace":"team-directory","tool":"get_team","args":{"id":"t1"},"ok":true,"bytes":33}"#
    private static let servers = ["Storage", "team-directory"]

    private func run(_ details: String? = nil, output: String = "", failed: Bool = false,
                     status: String = "Completed") -> ToolActivity {
        ToolActivity(id: "run", name: "mcp_run", summary: "mcp_run", output: output, arguments: Self.program,
                     failed: failed, status: status, details: details)
    }

    private struct Row: Equatable {
        let title: String
        let chip: String?
        let facts: [ToolFact]
    }

    private func row(_ tool: ToolActivity) -> Row {
        let value = ToolPresentation(tool, servers: Self.servers)
        return Row(title: value.title, chip: value.chip, facts: value.facts)
    }

    @Test func rowsSummarizeTheServersCalledOrHowTheRunStopped() {
        let cases: [(name: String, tool: ToolActivity, want: Row)] = [
            ("running", run(status: "Running…"), Row(title: "Codemode", chip: "2 lines", facts: [])),
            ("answered across servers",
             run(#"{"outcome":"answered","calls":[\#(Self.storage),\#(Self.teams),\#(Self.storage)],"remote_bytes":7275}"#),
             Row(title: "Codemode", chip: "Storage, team-directory · 3 calls", facts: [])),
            ("answered with one call",
             run(#"{"outcome":"answered","calls":[\#(Self.teams)],"remote_bytes":33}"#),
             Row(title: "Codemode", chip: "team-directory · 1 call", facts: [])),
            ("answered without calls", run(#"{"outcome":"answered","calls":[],"remote_bytes":0}"#),
             Row(title: "Codemode", chip: "no calls", facts: [])),
            ("syntax error", run(#"{"outcome":"syntax_error","calls":[],"remote_bytes":0}"#, failed: true),
             Row(title: "Codemode", chip: "2 lines",
                 facts: [ToolFact(text: "syntax error", tone: .danger, monospaced: false)])),
            ("error after calls",
             run(#"{"outcome":"error","calls":[\#(Self.storage),\#(Self.teams)],"remote_bytes":3654}"#, failed: true),
             Row(title: "Codemode", chip: "Storage, team-directory · 2 calls",
                 facts: [ToolFact(text: "failed", tone: .danger, monospaced: false)])),
            ("a bound",
             run(#"{"outcome":"limit","limit":"time","calls":[\#(Self.storage)],"remote_bytes":3621}"#, failed: true),
             Row(title: "Codemode", chip: "Storage · 1 call",
                 facts: [ToolFact(text: "time limit", tone: .danger, monospaced: false)])),
        ]
        for testCase in cases {
            #expect(row(testCase.tool) == testCase.want, "\(testCase.name)")
        }
    }

    @Test func aRunShowsItsDurationAndTheServersIcon() {
        let tool = run(#"{"outcome":"answered","calls":[],"remote_bytes":0}"#)
        let value = ToolPresentation(tool, servers: Self.servers)
        #expect(value.showsDuration)
        #expect(value.expandable)
        #expect(ToolCallRowModel.icon(for: tool, presentation: value) == .plugsConnected)
    }

    @Test func theWellHasTheProgramWithoutItsSurroundingBlankLines() throws {
        let value = try #require(ToolPresentation(run(status: "Running…")).programRun)
        #expect(value.program == "const page = await storage.list_buckets({})\nreturn page.items[0].name")
    }

    @Test func otherToolsAreNotPrograms() {
        #expect(ToolPresentation(ToolActivity(id: "t", name: "read", summary: "read", output: "", failed: false)).programRun == nil)
    }
}
