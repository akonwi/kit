import Foundation

public typealias WireBackgroundTask = Components.Schemas.BackgroundTask
public typealias WireBackgroundTaskLog = Components.Schemas.BackgroundTaskLog

/// A session's background task (ADR 0091): a bash command its model started
/// under a key, which outlives the call that started it. The server owns it;
/// a client holds the latest state it has heard of, without its output.
public struct BackgroundTaskRecord: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let sessionID: String
    public let key: String
    public let command: String
    /// The canonical status: running, completed, timed_out, cancelled, or
    /// interrupted.
    public let status: String
    public let exitCode: Int?
    /// The signal that killed a completed command, such as SIGKILL.
    public let signal: String?
    /// Who cancelled a cancelled task: agent, user, or deletion.
    public let cancelledBy: String?
    public let startedAt: String
    public let completedAt: String?
    public let logPath: String

    public static let statuses: Set<String> = ["running", "completed", "timed_out", "cancelled", "interrupted"]
    /// The most tasks a query returns in one page.
    public static let maxPageSize = 100
    /// The most bytes one log read returns.
    public static let maxLogChunk = 64 * 1024

    public init(id: String, sessionID: String, key: String, command: String, status: String, exitCode: Int? = nil,
                signal: String? = nil, cancelledBy: String? = nil, startedAt: String, completedAt: String? = nil,
                logPath: String = "") {
        self.id = id
        self.sessionID = sessionID
        self.key = key
        self.command = command
        self.status = status
        self.exitCode = exitCode
        self.signal = signal
        self.cancelledBy = cancelledBy
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.logPath = logPath
    }

    /// A task the server reported, checked across the wire.
    public init(_ wire: WireBackgroundTask, session: String? = nil) throws {
        guard wire.id.hasPrefix("task_"), Self.validKey(wire.key), !wire.sessionId.isEmpty,
              session.map({ $0 == wire.sessionId }) ?? true,
              !wire.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              wire.command.utf8.count <= 64 * 1024, Self.statuses.contains(wire.status),
              Self.validEnding(status: wire.status, exitCode: wire.exitCode, signal: wire.signal,
                               cancelledBy: wire.cancelledBy, startedAt: wire.startedAt,
                               completedAt: wire.completedAt),
              (wire.outcome ?? "") == Self.outcome(status: wire.status, exitCode: wire.exitCode, signal: wire.signal)
        else { throw ClientError.invalidPayload }
        self.init(id: wire.id, sessionID: wire.sessionId, key: wire.key, command: wire.command, status: wire.status,
                  exitCode: wire.exitCode, signal: wire.signal.flatMap { $0.isEmpty ? nil : $0 },
                  cancelledBy: wire.cancelledBy.flatMap { $0.isEmpty ? nil : $0 }, startedAt: wire.startedAt,
                  completedAt: wire.completedAt.flatMap { $0.isEmpty ? nil : $0 }, logPath: wire.logPath)
    }

    /// The settled task a task_result boundary from `source` reports in its
    /// details, or nil when they don't agree with it.
    public static func result(details: Data, source: String?, session: String) -> BackgroundTaskRecord? {
        struct Details: Decodable {
            let version: Int
            let taskId: String
            let key: String
            let command: String
            let status: String
            let exitCode: Int?
            let signal: String?
            let cancelledBy: String?
            let startedAt: String
            let completedAt: String
            let logPath: String?
        }
        guard let value = try? JSONDecoder().decode(Details.self, from: details), value.version == 1,
              value.taskId.hasPrefix("task_"), value.key == source, validKey(value.key),
              !value.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              statuses.contains(value.status), value.status != "running",
              validEnding(status: value.status, exitCode: value.exitCode, signal: value.signal,
                          cancelledBy: value.cancelledBy, startedAt: value.startedAt,
                          completedAt: value.completedAt) else { return nil }
        return BackgroundTaskRecord(id: value.taskId, sessionID: session, key: value.key, command: value.command,
                              status: value.status, exitCode: value.exitCode,
                              signal: value.signal.flatMap { $0.isEmpty ? nil : $0 },
                              cancelledBy: value.cancelledBy.flatMap { $0.isEmpty ? nil : $0 },
                              startedAt: value.startedAt, completedAt: value.completedAt, logPath: value.logPath ?? "")
    }

    /// Whether how a task ended matches its status, as the server checks it:
    /// only a settled task has an end time, no earlier than its start; a
    /// completed one, and only it, has an exit code or a signal, not both;
    /// and only a cancelled one a canceller, which it must have.
    static func validEnding(status: String, exitCode: Int?, signal: String?, cancelledBy: String?,
                            startedAt: String, completedAt: String?) -> Bool {
        let signal = signal.flatMap { $0.isEmpty ? nil : $0 }
        let cancelledBy = cancelledBy.flatMap { $0.isEmpty ? nil : $0 }
        let completedAt = completedAt.flatMap { $0.isEmpty ? nil : $0 }
        guard statuses.contains(status), let started = date(startedAt) else { return false }
        if status == "running" {
            guard completedAt == nil else { return false }
        } else {
            guard let completedAt, let completed = date(completedAt), completed >= started else { return false }
        }
        let exited = exitCode != nil || signal != nil
        guard exited == (status == "completed"), exitCode == nil || signal == nil,
              (signal?.utf8.count ?? 0) <= 32 else { return false }
        guard (status == "cancelled") == (cancelledBy != nil) else { return false }
        return cancelledBy.map { cancellers.contains($0) } ?? true
    }

    /// The outcome the server lists for a task with `status`, or "" for a
    /// running one.
    static func outcome(status: String, exitCode: Int?, signal: String?) -> String {
        switch status {
        case "completed": exitCode == 0 && (signal ?? "").isEmpty ? "succeeded" : "failed"
        case "running": ""
        default: status
        }
    }

    /// The parties that cancel a task.
    static let cancellers: Set<String> = ["agent", "user", "deletion"]

    /// Whether a key is 1–64 ASCII letters, digits, '.', '_', ':' or '-'.
    public static func validKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= 64 && key.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == 0x2E || $0 == 0x5F || $0 == 0x3A || $0 == 0x2D
        }
    }

    static func date(_ value: String) -> Date? {
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = precise.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }

    /// The task as a record of a session, for one known only from its
    /// outcome's row, which doesn't name the session.
    public func inSession(_ id: String) -> BackgroundTaskRecord {
        BackgroundTaskRecord(id: self.id, sessionID: id, key: key, command: command, status: status, exitCode: exitCode,
                       signal: signal, cancelledBy: cancelledBy, startedAt: startedAt, completedAt: completedAt,
                       logPath: logPath)
    }

    public var running: Bool { status == "running" }
    /// The command exited by itself with status 0.
    public var succeeded: Bool { status == "completed" && signal == nil && exitCode == 0 }
    public var started: Date? { Self.date(startedAt) }
    public var completed: Date? { completedAt.flatMap(Self.date) }

    /// How the task's state is drawn in rows and tabs.
    public enum Mark: Equatable, Sendable {
        case running, succeeded, failed, timedOut, stopped
    }

    public var mark: Mark {
        if running { return .running }
        if succeeded { return .succeeded }
        switch status {
        case "timed_out": return .timedOut
        case "cancelled", "interrupted": return .stopped
        default: return .failed
        }
    }

    /// How long the task has run, or ran.
    public func duration(now: Date = Date()) -> TimeInterval {
        guard let started else { return 0 }
        return max(0, (completed ?? now).timeIntervalSince(started))
    }

    /// A duration as the server writes a task's: 38s, 4m12s, 2h05m.
    public static func format(_ interval: TimeInterval) -> String {
        let seconds = Int(max(0, interval))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" + String(format: "%02ds", seconds % 60) }
        return "\(seconds / 3600)h" + String(format: "%02dm", seconds % 3600 / 60)
    }

    /// A running clock, such as 1:24 or 1:02:05.
    public static func clock(_ interval: TimeInterval) -> String {
        let seconds = Int(max(0, interval))
        if seconds < 3600 { return "\(seconds / 60):" + String(format: "%02d", seconds % 60) }
        return "\(seconds / 3600):" + String(format: "%02d:%02d", seconds % 3600 / 60, seconds % 60)
    }

    /// How a settled task ended, before its duration, or nil for a success
    /// or an ending that only its title says.
    public var ending: String? {
        switch status {
        case "completed":
            if let signal { return signal }
            if let exitCode, exitCode != 0 { return "exit \(exitCode)" }
            return nil
        default: return nil
        }
    }

    /// What a settled task's Start task row trails with: how it ended, then
    /// its duration.
    public func callFacts(now: Date = Date()) -> [String] {
        let ran = Self.format(duration(now: now))
        switch status {
        case "running": return []
        case "timed_out": return ["Timed out", ran]
        case "cancelled": return ["Stopped", ran]
        case "interrupted": return ["Interrupted"]
        default: return (ending.map { [$0] } ?? []) + [ran]
        }
    }

    /// What a task_result row's title says happened.
    public var resultTitle: String {
        switch mark {
        case .running: return "Task running"
        case .succeeded: return "Task finished"
        case .failed: return "Task failed"
        case .timedOut: return "Task timed out"
        case .stopped: return status == "interrupted" ? "Task interrupted" : "Task stopped"
        }
    }

    /// What a task_result row trails with: how a failure ended, who stopped
    /// a stopped task, why an interrupted one ended, and the duration.
    public func resultFacts(now: Date = Date()) -> [String] {
        let ran = Self.format(duration(now: now))
        switch status {
        case "interrupted": return ["Server restart"]
        case "cancelled": return cancelledBy == "user" ? ["By you", ran] : [ran]
        default: return (ending.map { [$0] } ?? []) + [ran]
        }
    }

    /// The one line a result row copies, such as `lint exited 1 after 38s`.
    public func summary(now: Date = Date()) -> String {
        let ran = Self.format(duration(now: now))
        switch status {
        case "completed":
            if let signal { return "\(key) was killed by \(signal) after \(ran)" }
            if let exitCode, exitCode != 0 { return "\(key) exited \(exitCode) after \(ran)" }
            return "\(key) finished after \(ran)"
        case "timed_out": return "\(key) timed out after \(ran)"
        case "cancelled": return cancelledBy == "user" ? "\(key) was stopped by you after \(ran)" : "\(key) was stopped after \(ran)"
        case "interrupted": return "\(key) was interrupted after \(ran)"
        default: return "\(key) is running"
        }
    }

    /// The key a bash call's arguments start a background task under, or
    /// nil for a foreground command.
    public static func key(bashArguments arguments: String?) -> String? {
        guard let arguments, let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any],
              let key = (object["background"] as? String)?.trimmingCharacters(in: .whitespaces), !key.isEmpty else { return nil }
        return key
    }

    /// The command a bash call's arguments run.
    public static func command(bashArguments arguments: String?) -> String? {
        guard let arguments, let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else { return nil }
        return object["command"] as? String
    }

    /// The ID of the task a background bash call's result details name.
    public static func startedID(details: String?) -> String? {
        guard let details, let object = try? JSONSerialization.jsonObject(with: Data(details.utf8)) as? [String: Any],
              let id = object["taskId"] as? String, id.hasPrefix("task_") else { return nil }
        return id
    }
}

/// The tasks a client knows of for one session, by ID. A settled task is
/// never replaced by a running one, since an event or snapshot can lag one
/// already seen.
public struct BackgroundTaskSet: Sendable, Equatable {
    public private(set) var byID: [String: BackgroundTaskRecord] = [:]

    public init(_ tasks: [BackgroundTaskRecord] = []) {
        for task in tasks { upsert(task) }
    }

    @discardableResult
    public mutating func upsert(_ task: BackgroundTaskRecord) -> Bool {
        if let known = byID[task.id], !known.running, task.running { return false }
        guard byID[task.id] != task else { return false }
        byID[task.id] = task
        return true
    }

    public subscript(id: String) -> BackgroundTaskRecord? { byID[id] }

    /// The most recently started task under a key.
    public func latest(key: String) -> BackgroundTaskRecord? {
        byID.values.filter { $0.key == key }.max { a, b in
            a.startedAt == b.startedAt ? a.id < b.id : (a.started ?? .distantPast) < (b.started ?? .distantPast)
        }
    }

    /// Running tasks, oldest first.
    public var running: [BackgroundTaskRecord] {
        byID.values.filter(\.running).sorted { ($0.started ?? .distantPast) < ($1.started ?? .distantPast) }
    }

    public var isEmpty: Bool { byID.isEmpty }
}

/// A range of a task's log.
public struct BackgroundTaskLogChunk: Sendable, Equatable {
    public let data: Data
    public let offset: Int64
    public let nextOffset: Int64
    public let size: Int64
    /// Whether the task has ended, so the log grows no more.
    public let settled: Bool

    public init(data: Data, offset: Int64, nextOffset: Int64, size: Int64, settled: Bool) {
        self.data = data
        self.offset = offset
        self.nextOffset = nextOffset
        self.size = size
        self.settled = settled
    }

    init(_ wire: WireBackgroundTaskLog) throws {
        guard let bytes = Data(base64Encoded: wire.data), wire.offset >= 0,
              bytes.count <= BackgroundTaskRecord.maxLogChunk,
              wire.nextOffset == wire.offset + Int64(bytes.count), wire.size >= wire.nextOffset else { throw ClientError.invalidPayload }
        self.init(data: bytes, offset: wire.offset, nextOffset: wire.nextOffset, size: wire.size, settled: wire.settled)
    }
}

/// Which of a session's tasks a listing reads.
public enum BackgroundTaskListing: Sendable, Equatable {
    /// Every task.
    case all
    /// The tasks that run.
    case running
    /// Settled tasks whose outcomes haven't reached the session yet.
    case undelivered
}

/// One page of a session's tasks, newest first.
public struct BackgroundTaskPage: Sendable, Equatable {
    public let tasks: [BackgroundTaskRecord]
    /// Where the next page starts, or nil after the last.
    public let nextCursor: String?

    public init(tasks: [BackgroundTaskRecord], nextCursor: String?) {
        self.tasks = tasks
        self.nextCursor = nextCursor
    }
}

/// Reads and stops a session's background tasks.
public protocol BackgroundTaskClient: SessionClient {
    /// A session's tasks, newest first; `running` limits them to running
    /// ones.
    func backgroundTasks(session: String, running: Bool, limit: Int) async throws -> [BackgroundTaskRecord]
    /// A page of a session's tasks, newest first, from `cursor`, or from
    /// the first when it's nil.
    func backgroundTaskPage(session: String, listing: BackgroundTaskListing, limit: Int,
                            cursor: String?) async throws -> BackgroundTaskPage
    /// Asks the server to stop a running task, returning its record.
    func cancelBackgroundTask(session: String, id: String) async throws -> BackgroundTaskRecord
    /// A range of a task's log from an offset.
    func readBackgroundTaskLog(session: String, id: String, offset: Int64) async throws -> BackgroundTaskLogChunk
}

extension ServerClient: BackgroundTaskClient {
    public func backgroundTasks(session: String, running: Bool, limit: Int) async throws -> [BackgroundTaskRecord] {
        try await resolve().backgroundTasks(session: session, running: running, limit: limit)
    }

    public func backgroundTaskPage(session: String, listing: BackgroundTaskListing, limit: Int,
                                   cursor: String?) async throws -> BackgroundTaskPage {
        try await resolve().backgroundTaskPage(session: session, listing: listing, limit: limit, cursor: cursor)
    }

    public func cancelBackgroundTask(session: String, id: String) async throws -> BackgroundTaskRecord {
        try await resolve().cancelBackgroundTask(session: session, id: id)
    }

    public func readBackgroundTaskLog(session: String, id: String, offset: Int64) async throws -> BackgroundTaskLogChunk {
        try await resolve().readBackgroundTaskLog(session: session, id: id, offset: offset)
    }
}

/// A task's log as lines, read in chunks. Partial lines wait for their end;
/// escape sequences, what a carriage return wrote over, and invalid UTF-8
/// are cleaned as a terminal would show them. Only the most recent lines
/// are kept.
public struct BackgroundTaskLogLines: Sendable, Equatable {
    public private(set) var lines: [String] = []
    /// Whether earlier output isn't shown.
    public private(set) var clipped = false
    private var partial = Data()
    private var skipsLine = false
    public let limit: Int

    /// How much of a long log's end a reader starts from.
    public static let tailBytes: Int64 = 256 * 1024

    public init(limit: Int = 4000) {
        self.limit = limit
    }

    /// The unfinished last line, as shown.
    public var pending: String? { partial.isEmpty ? nil : Self.printable(partial) }

    /// Starts over from an offset within a long log, from the line after the
    /// one it cuts.
    public mutating func clip() {
        lines = []
        partial = Data()
        clipped = true
        skipsLine = true
    }

    public mutating func append(_ data: Data, complete: Bool) {
        partial.append(data)
        while let newline = partial.firstIndex(of: 0x0A) {
            let line = partial[partial.startIndex..<newline]
            partial = Data(partial[partial.index(after: newline)...])
            add(Self.printable(Data(line)))
        }
        if complete, !partial.isEmpty {
            add(Self.printable(partial))
            partial = Data()
        }
    }

    private mutating func add(_ line: String) {
        if skipsLine { skipsLine = false; return }
        lines.append(line)
        if lines.count > limit {
            lines.removeFirst(lines.count - limit)
            clipped = true
        }
    }

    private static let escapes = try! NSRegularExpression(pattern: "\u{1B}(\\[[0-?]*[ -/]*[@-~]|\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)|[@-Z\\\\-_])")

    /// A log line as a terminal would leave it.
    public static func printable(_ data: Data) -> String {
        var text = String(decoding: data, as: UTF8.self)
        text = escapes.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        if text.hasSuffix("\r") { text.removeLast() }
        if let last = text.lastIndex(of: "\r") { text = String(text[text.index(after: last)...]) }
        return text.replacingOccurrences(of: "\t", with: "    ")
    }
}
