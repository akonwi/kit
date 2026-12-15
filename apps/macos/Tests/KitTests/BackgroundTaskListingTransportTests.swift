import Foundation
import Synchronization
import Testing
@testable import Kit

/// A session with more running and undelivered tasks than its snapshot
/// lists, on port 19281. The snapshot lists task_1 and says there are more;
/// the listing has two pages of running tasks and one of undelivered ones.
/// The event stream stays open and quiet.
///
/// On port 19282 a turn ends while the listing reads: its first page,
/// task_5, is answered while the refresh that follows the turn waits, and
/// the refreshed snapshot lists every task, task_1 settled.
private final class UnlistedTasksResponse: URLProtocol, @unchecked Sendable {
    struct State {
        /// Each listing read, as "state:cursor:delivered", by port.
        var queries: [Int: [String]] = [:]
        var snapshots: [Int: Int] = [:]
        /// Whether the read after a stale page began, on 19282.
        var staleListingWentOn = false
        var refreshed = false
    }
    static let state = Mutex(State())
    static func queries(_ port: Int) -> [String] { state.withLock { $0.queries[port] ?? [] } }

    static func task(_ number: Int, running: Bool) -> String {
        let ending = running ? "" : #","completedAt":"2026-11-01T12:04:12Z","exitCode":0,"outcome":"succeeded","delivered":false"#
        return #"{"id":"task_\#(number)","sessionId":"s","key":"job\#(number)","command":"make job\#(number)","cwd":"/tmp","status":"\#(running ? "running" : "completed")","startedAt":"2026-11-01T12:00:00Z","logPath":"/tasks/task_\#(number).log"\#(ending)}"#
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    static func snapshot(cursor: Int, tasks: String, more: Bool) -> String {
        #"{"session":{"id":"s","name":"Test","cwd":"/tmp","model":"m","thinkingLevel":"high","configurationRevision":0,"createdAt":"","updatedAt":""},"usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"reasoning":0,"totalTokens":0,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"followUps":{"count":0},"messages":[],"eventStreamId":"stream","eventCursor":\#(cursor),"tasks":[\#(tasks)]\#(more ? #","moreTasks":true"# : "")}"#
    }

    static func frame(_ events: [String], first: Int, last: Int) -> String {
        "event: session.events\ndata: {\"streamId\":\"stream\",\"firstSequence\":\(first),\"lastSequence\":\(last),\"events\":[\(events.joined(separator: ","))]}\n\n"
    }

    static func event(_ sequence: Int, _ fields: String) -> String {
        #"{"streamId":"stream","sequence":\#(sequence),"sessionId":"s",\#(fields)}"#
    }

    /// Waits on a background queue until `ready`, then runs `then`.
    private func after(_ ready: @escaping @Sendable () -> Bool, _ then: @escaping @Sendable () -> Void) {
        DispatchQueue.global().async {
            while !ready() { usleep(5_000) }
            then()
        }
    }

    override func startLoading() {
        let url = request.url!
        let port = url.port!
        if url.path.hasSuffix("/events/stream") {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
            guard port == 19282 else { return }
            client?.urlProtocol(self, didLoad: Data(Self.frame([
                Self.event(1, #""turnId":"t","kind":"turn.started","status":"running""#),
                Self.event(2, #""turnId":"t","kind":"turn.completed","status":"completed""#),
            ], first: 1, last: 2).utf8))
            // Once the refresh is in, a page request marks that the stream
            // went on past everything read before it.
            let later = Self.frame([Self.event(3, #""kind":"url.open.requested","url":"https://example.com/after""#)], first: 3, last: 3)
            after({ Self.state.withLock { $0.refreshed } }) { [self] in
                client?.urlProtocol(self, didLoad: Data(later.utf8))
            }
        } else if url.path.hasSuffix("/background-tasks/query") {
            let query = (try? JSONSerialization.jsonObject(with: Self.bodyData(request) ?? Data())) as? [String: Any] ?? [:]
            let state = query["state"] as? String ?? ""
            let cursor = query["cursor"] as? String ?? ""
            let delivered = (query["delivered"] as? Bool).map { "\($0)" } ?? ""
            Self.state.withLock { $0.queries[port, default: []].append("\(state):\(cursor):\(delivered)") }
            if port == 19282 {
                guard state == "running" else {
                    // The stale page has been handed over before this read.
                    Self.state.withLock { $0.staleListingWentOn = true }
                    respond(url, body: #"{"tasks":[]}"#)
                    return
                }
                after({ Self.state.withLock { ($0.snapshots[port] ?? 0) >= 2 } }) { [self] in
                    respond(url, body: #"{"tasks":[\#(Self.task(5, running: true))]}"#)
                }
                return
            }
            let page = switch (state, cursor) {
            case ("running", ""): #"{"tasks":[\#(Self.task(2, running: true))],"nextCursor":"c2"}"#
            case ("running", "c2"): #"{"tasks":[\#(Self.task(3, running: true))]}"#
            default: #"{"tasks":[\#(Self.task(4, running: false))]}"#
            }
            respond(url, body: page)
        } else {
            let count = Self.state.withLock { state in
                state.snapshots[port, default: 0] += 1
                return state.snapshots[port]!
            }
            guard count > 1 else {
                respond(url, body: Self.snapshot(cursor: 0, tasks: Self.task(1, running: true), more: true))
                return
            }
            let settled = Self.task(1, running: false)
            after({ Self.state.withLock { $0.staleListingWentOn } }) { [self] in
                respond(url, body: Self.snapshot(cursor: 2, tasks: settled, more: false))
                Self.state.withLock { $0.refreshed = true }
            }
        }
    }

    override func stopLoading() {}

    private func respond(_ url: URL, body: String) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func bodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            result.append(buffer, count: count)
        }
        return result
    }
}

private actor TaskDeliveries {
    private(set) var last: SessionExcerpt?
    func record(_ session: SessionExcerpt) { last = session }
    var taskIDs: [String] { (last?.tasks ?? []).map(\.id).sorted() }
    var wentOn: Bool { last?.requestedPages?.isEmpty == false }
}

struct BackgroundTaskListingTransportTests {
    private func watch(_ port: Int) throws -> (Task<Void, any Error>, TaskDeliveries) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnlistedTasksResponse.self]
        let client = try HTTPClient(endpoint: URL(string: "http://127.0.0.1:\(port)")!, token: "test",
                                    instance: "test", serverID: "test", configuration: configuration)
        let deliveries = TaskDeliveries()
        return (Task { try await client.watch("s") { await deliveries.record($0) } }, deliveries)
    }

    @Test func aWatchReadsTheTasksItsSnapshotLeftOut() async throws {
        let (watch, deliveries) = try watch(19281)
        defer { watch.cancel() }
        try await eventually { await deliveries.taskIDs.count == 4 }
        #expect(await deliveries.taskIDs == ["task_1", "task_2", "task_3", "task_4"])
        #expect(await deliveries.last?.task("task_4")?.running == false)
        #expect(UnlistedTasksResponse.queries(19281) == ["running::", "running:c2:", "settled::false"])
    }

    @Test func aPageReadBeforeARefreshIsDropped() async throws {
        let (watch, deliveries) = try watch(19282)
        defer { watch.cancel() }
        try await eventually { await deliveries.wentOn }
        #expect(await deliveries.taskIDs == ["task_1"])
        #expect(await deliveries.last?.task("task_1")?.running == false)
        #expect(UnlistedTasksResponse.queries(19282) == ["running::", "settled::false"])
    }
}

struct BackgroundTaskMergeTests {
    private func task(_ id: String, _ status: String) -> BackgroundTaskRecord {
        BackgroundTaskRecord(id: id, sessionID: "s", key: id, command: "make", status: status, exitCode: status == "completed" ? 0 : nil,
                             signal: nil, cancelledBy: nil, startedAt: "2026-11-01T12:00:00Z",
                             completedAt: status == "running" ? nil : "2026-11-01T12:04:12Z")
    }

    @Test func listedTasksJoinTheKnownOnesWithoutUndoingAnEnd() {
        var session = SessionExcerpt(id: "s", title: "T", sourceTitle: "", model: "m", thinking: "high",
                                     workspace: "W", date: "", messages: [])
        session.tasks = [task("task_1", "completed")]
        let added = session.noteTasks([task("task_1", "running"), task("task_2", "running")])
        #expect(added)
        #expect(session.tasks?.map(\.id) == ["task_1", "task_2"])
        #expect(session.task("task_1")?.status == "completed")
        let repeated = session.noteTasks([task("task_2", "running")])
        #expect(repeated == false)
        let settled = session.noteTasks([task("task_2", "completed")])
        #expect(settled)
        #expect(session.task("task_2")?.status == "completed")
    }
}
