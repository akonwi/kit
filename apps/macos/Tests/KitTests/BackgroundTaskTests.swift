import Foundation
import KitConversationUI
import KitPresentation
import Testing
@testable import Kit

/// Background tasks (ADR 0091) as the app projects and presents them.
@MainActor struct BackgroundTaskTests {
    private static let snapshotJSON = #"{"session":{"id":"s","name":"Test","cwd":"/tmp","model":"m","thinkingLevel":"high","configurationRevision":0,"createdAt":"","updatedAt":""},"usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"reasoning":0,"totalTokens":0,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"followUps":{"count":0}"#

    private func snapshot(tasks: [[String: Any]] = []) throws -> WireSessionSnapshot {
        let listed = try String(data: JSONSerialization.data(withJSONObject: tasks), encoding: .utf8)!
        return try JSONDecoder().decode(WireSessionSnapshot.self, from: Data((Self.snapshotJSON + #","tasks":"# + listed + "}").utf8))
    }

    private func wire(_ id: String = "task_1", key: String = "tests", status: String = "running",
                      exitCode: Int? = nil, cancelledBy: String? = nil) -> [String: Any] {
        var value: [String: Any] = ["id": id, "sessionId": "s", "key": key, "command": "go test ./...", "cwd": "/tmp",
                                    "status": status, "startedAt": "2026-11-01T12:00:00Z", "logPath": "/tasks/\(id).log"]
        if status != "running" { value["completedAt"] = "2026-11-01T12:04:12Z" }
        if let exitCode { value["exitCode"] = exitCode }
        if let cancelledBy { value["cancelledBy"] = cancelledBy }
        switch status {
        case "running": break
        case "completed": value["outcome"] = exitCode == 0 ? "succeeded" : "failed"
        default: value["outcome"] = status
        }
        return value
    }

    private func event(_ kind: String, _ fields: [String: Any]) throws -> WireSessionEvent {
        var json: [String: Any] = ["streamId": "stream", "sequence": 1, "sessionId": "s", "turnId": "t", "kind": kind]
        json.merge(fields) { _, new in new }
        return try JSONDecoder().decode(WireSessionEvent.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func task(_ status: String, exitCode: Int? = nil, cancelledBy: String? = nil, signal: String? = nil) -> BackgroundTaskRecord {
        BackgroundTaskRecord(id: "task_1", sessionID: "s", key: "tests", command: "go test ./...", status: status,
                       exitCode: exitCode, signal: signal, cancelledBy: cancelledBy, startedAt: "2026-11-01T12:00:00Z",
                       completedAt: status == "running" ? nil : "2026-11-01T12:04:12Z")
    }

    @Test func aTaskStartsAndSettlesFromTheStreamAndAStaleStartChangesNothing() throws {
        var state = try SessionEventProjection(snapshot())
        try state.apply(event("task.started", ["turnId": "", "task": wire()]))
        #expect(state.session.tasks?.map(\.status) == ["running"])
        try state.apply(event("task.completed", ["turnId": "", "task": wire(status: "completed", exitCode: 1)]))
        try state.apply(event("task.started", ["turnId": "", "task": wire()]))
        #expect(state.session.task("task_1")?.status == "completed")
        #expect(state.session.task("task_1")?.exitCode == 1)
        #expect(state.session.latestTask(key: "tests")?.mark == .failed)
    }

    @Test func aSnapshotListsItsTasksAndAResultBoundaryShowsOneRow() throws {
        var state = try SessionEventProjection(snapshot(tasks: [wire()]))
        #expect(state.session.tasks?.map(\.id) == ["task_1"])
        let details: [String: Any] = ["version": 1, "taskId": "task_1", "key": "tests", "command": "go test ./...",
                                      "status": "completed", "exitCode": 0, "startedAt": "2026-11-01T12:00:00Z",
                                      "completedAt": "2026-11-01T12:04:12Z", "logPath": "/tasks/task_1.log"]
        let created = try event("boundary.created", [
            "turnId": "", "boundaryId": "task_1", "boundaryKind": "task_result", "boundarySource": "tests",
            "createdAt": "2026-11-01T12:04:12Z", "details": details,
            "content": [["kind": "text", "text": "[task_result from tests]"]],
        ])
        try state.apply(created)
        try state.apply(created)
        #expect(state.session.messages.map(\.role) == ["task"])
        #expect(state.session.messages.first?.task?.succeeded == true)
        #expect(state.session.messages.first?.text == "tests finished after 4m12s")
        #expect(state.session.task("task_1")?.running == false)
        #expect(state.session.task("task_1")?.sessionID == "s")
    }

    @Test func aTaskOfAnotherSessionIsRefused() throws {
        var state = try SessionEventProjection(snapshot())
        var other = wire()
        other["sessionId"] = "elsewhere"
        #expect(throws: ClientError.self) { try state.apply(event("task.started", ["turnId": "", "task": other])) }
    }

    @Test func aTaskWhoseEndingDisagreesWithItsStatusIsRefused() throws {
        var neitherExit = wire(status: "completed")
        neitherExit["outcome"] = "failed"
        var bothExits = wire(status: "completed", exitCode: 1)
        bothExits["signal"] = "SIGKILL"
        var runningWithSignal = wire()
        runningWithSignal["signal"] = "SIGTERM"
        var earlyEnd = wire(status: "completed", exitCode: 1)
        earlyEnd["completedAt"] = "2026-11-01T11:00:00Z"
        var wrongOutcome = wire(status: "completed", exitCode: 1)
        wrongOutcome["outcome"] = "succeeded"
        let refused: [String: [String: Any]] = [
            "a completion without an exit": neitherExit,
            "an exit code and a signal": bothExits,
            "a running task with a signal": runningWithSignal,
            "a canceller of a running task": wire(cancelledBy: "agent"),
            "an unknown canceller": wire(status: "cancelled", cancelledBy: "robot"),
            "a cancellation without a canceller": wire(status: "cancelled"),
            "an end before the start": earlyEnd,
            "an outcome another exit has": wrongOutcome,
        ]
        for (name, task) in refused {
            var state = try SessionEventProjection(snapshot())
            #expect(throws: ClientError.self, "\(name)") {
                try state.apply(event("task.completed", ["turnId": "", "task": task]))
            }
        }
    }

    @Test func aBackgroundCallsRowFollowsItsTask() throws {
        let call = ToolActivity(id: "c1", name: "bash", summary: "", output: "Started task",
                                arguments: #"{"command":"go test ./...","background":"tests"}"#, failed: false,
                                details: #"{"taskId":"task_1","key":"tests","logPath":"/tasks/task_1.log"}"#)
        let running = try #require(ToolCallRowModel.startTask(call, task: task("running")))
        #expect(running.title == "Start task")
        #expect(running.status == .running)
        #expect(running.chip?.text == "tests")
        #expect(running.note == "go test ./...")
        #expect(running.timing?.clock == true)
        let failed = try #require(ToolCallRowModel.startTask(call, task: task("completed", exitCode: 1)))
        #expect(failed.status == .failed)
        #expect(failed.facts.map(\.text) == ["exit 1", "4m12s"])
        #expect(failed.facts.map(\.tone) == [.danger, .muted])
        let timedOut = try #require(ToolCallRowModel.startTask(call, task: task("timed_out")))
        #expect(timedOut.status == .timedOut)
        #expect(timedOut.facts.map(\.text) == ["Timed out", "4m12s"])
        let foreground = ToolActivity(id: "c2", name: "bash", summary: "", output: "", arguments: #"{"command":"ls"}"#, failed: false)
        #expect(ToolCallRowModel.startTask(foreground, task: nil) == nil)
    }

    @Test func eachOutcomeReadsAsTheDesignSays() {
        let finished = ToolCallRowModel(taskResult: task("completed", exitCode: 0), id: "r")
        #expect(finished.title == "Task finished")
        #expect(finished.status == .finished)
        #expect(finished.icon == .check)
        #expect(finished.facts.map(\.text) == ["4m12s"])
        let failed = ToolCallRowModel(taskResult: task("completed", exitCode: 1), id: "r")
        #expect(failed.title == "Task failed")
        #expect(failed.facts.map(\.text) == ["exit 1", "4m12s"])
        let killed = ToolCallRowModel(taskResult: task("completed", signal: "SIGKILL"), id: "r")
        #expect(killed.facts.map(\.text) == ["SIGKILL", "4m12s"])
        let stopped = ToolCallRowModel(taskResult: task("cancelled", cancelledBy: "user"), id: "r")
        #expect(stopped.title == "Task stopped")
        #expect(stopped.status == .stopped)
        #expect(stopped.titleTone == .muted)
        #expect(stopped.facts.map(\.text) == ["By you", "4m12s"])
        let interrupted = ToolCallRowModel(taskResult: task("interrupted"), id: "r")
        #expect(interrupted.title == "Task interrupted")
        #expect(interrupted.facts.map(\.text) == ["Server restart"])
        #expect(task("completed", exitCode: 1).summary() == "tests exited 1 after 4m12s")
    }

    @Test func aLogReadsAsATerminalWouldLeaveIt() {
        var log = BackgroundTaskLogLines()
        log.append(Data("ok  a\n\u{1B}[32mok\u{1B}[0m\tb\n=== RUN".utf8), complete: false)
        #expect(log.lines == ["ok  a", "ok    b"])
        #expect(log.pending == "=== RUN")
        log.append(Data("  Test\n10%\r50%\r100%".utf8), complete: true)
        #expect(log.lines == ["ok  a", "ok    b", "=== RUN  Test", "100%"])
        #expect(log.pending == nil)
        var clipped = BackgroundTaskLogLines()
        clipped.clip()
        clipped.append(Data("cut line\nwhole line\n".utf8), complete: false)
        #expect(clipped.clipped)
        #expect(clipped.lines == ["whole line"])
    }

    @Test func durationsAndClocksReadAsTheServerWritesThem() {
        #expect(BackgroundTaskRecord.format(38) == "38s")
        #expect(BackgroundTaskRecord.format(252) == "4m12s")
        #expect(BackgroundTaskRecord.format(7500) == "2h05m")
        #expect(BackgroundTaskRecord.clock(84) == "1:24")
        #expect(BackgroundTaskRecord.clock(3725) == "1:02:05")
    }
}
