import Foundation
import OpenAPIRuntime
import Synchronization

/// An older server tells clients of no deletions (ADR 0089). Clients then let
/// go of a session only when they delete it themselves.
public struct SessionDeletionsNotServed: Error, Equatable {
    public init() {}
}

/// A client that hears which persisted sessions its server deletes (ADR 0089).
public protocol SessionDeletionWatchingClient: SessionClient {
    /// Runs one connection to the server's deletions: it subscribes, then
    /// asks which of `known` were deleted while it wasn't subscribed, then
    /// follows live deletions. It reports only sessions the server proves
    /// deleted, possibly more than once, and throws when the connection
    /// ends; `ClientError.disconnected` when it ended cleanly. A lookup that
    /// fails ends the connection without reporting anything from it.
    func watchSessionDeletions(known: @escaping @Sendable () async -> [String],
                               deleted: @escaping @Sendable ([String]) async -> Void) async throws
}

extension ServerClient: SessionDeletionWatchingClient {
    public func watchSessionDeletions(known: @escaping @Sendable () async -> [String],
                                      deleted: @escaping @Sendable ([String]) async -> Void) async throws {
        try await resolve().watchSessionDeletions(known: known, deleted: deleted)
    }
}

/// The records and lookups of the server's deletion notices, validated at the
/// client's boundary.
public enum SessionDeletionRecords {
    /// The only record name `streamServerEvents` declares.
    public static let recordName = "session.deleted"
    /// The most session IDs one lookup names.
    public static let lookupLimit = 256

    /// Whether `id` is a persisted session's server-made identifier:
    /// `session_` and 32 hexadecimal digits.
    public static func validSessionID(_ id: String) -> Bool {
        let prefix = "session_"
        guard id.hasPrefix(prefix) else { return false }
        let digits = id.utf8.dropFirst(prefix.utf8.count)
        return digits.count == 32 && digits.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }

    /// Decodes one dispatched stream event. Comment-only dispatches return
    /// nil. Any other event must be exactly one `session.deleted` record with
    /// a single data line and no id, naming a valid session.
    public static func decode(_ event: ServerSentEvent) throws -> String? {
        if event.event == nil, event.data == nil, event.id == nil, event.retry == nil { return nil }
        guard event.event == recordName, event.id == nil, event.retry == nil,
              let data = event.data, !data.contains("\n"), data.utf8.count <= 1024 else { throw ClientError.invalidPayload }
        let bytes = Data(data.utf8)
        guard StrictJSON.uniqueMembers(bytes),
              let payload = try? JSONDecoder().decode(Components.Schemas.SessionDeleted.self, from: bytes),
              validSessionID(payload.sessionId) else { throw ClientError.invalidPayload }
        return payload.sessionId
    }

    /// The valid, distinct IDs of `ids`, in order, in batches a lookup takes.
    public static func batches(_ ids: [String]) -> [[String]] {
        var seen = Set<String>()
        let unique = ids.filter { validSessionID($0) && seen.insert($0).inserted }
        return stride(from: 0, to: unique.count, by: lookupLimit).map { Array(unique[$0..<min($0 + lookupLimit, unique.count)]) }
    }

    /// Checks a lookup's answer: distinct valid IDs, each one it asked about.
    public static func validated(_ deleted: [String], asked: [String]) throws -> [String] {
        let asked = Set(asked)
        var seen = Set<String>()
        guard deleted.count <= lookupLimit,
              deleted.allSatisfy({ validSessionID($0) && asked.contains($0) && seen.insert($0).inserted })
        else { throw ClientError.invalidPayload }
        return deleted
    }
}

/// Keeps a server's deletion notices coming across reconnects (ADR 0089).
public enum SessionDeletionWatch {
    /// Why a watch stopped.
    public enum Ending: Equatable, Sendable {
        /// The task was cancelled.
        case cancelled
        /// The server predates deletion notices.
        case notServed
        /// The server refused the watch, or answered in a way retrying can't
        /// fix, such as an incompatible or malformed response.
        case refused
    }

    /// Runs connections until the task is cancelled or the server can't
    /// serve the watch, waiting between them with backoff from `floor` to
    /// `ceiling`. `known` is asked on every connection. `deleted` never runs
    /// after cancellation.
    public static func run(client: any SessionDeletionWatchingClient,
                           known: @escaping @Sendable () async -> [String],
                           deleted: @escaping @Sendable ([String]) async -> Void,
                           floor: Duration = .seconds(1), ceiling: Duration = .seconds(15)) async -> Ending {
        var delay = floor
        while !Task.isCancelled {
            // The server asks for known sessions once its stream is open, so a
            // connection that got that far starts the backoff over.
            let opened = Flag()
            do {
                try await client.watchSessionDeletions(known: {
                    opened.set()
                    return await known()
                }) { ids in
                    guard !Task.isCancelled, !ids.isEmpty else { return }
                    await deleted(ids)
                }
            } catch {
                if isCancellation(error) || Task.isCancelled { return .cancelled }
                if let ending = terminal(error) { return ending }
            }
            if opened.isSet { delay = floor }
            do { try await Task.sleep(for: delay) } catch { return .cancelled }
            delay = min(delay * 2, ceiling)
        }
        return .cancelled
    }

    private final class Flag: Sendable {
        private let value = Mutex(false)
        func set() { value.withLock { $0 = true } }
        var isSet: Bool { value.withLock { $0 } }
    }

    /// The ending a failure means, or nil when reconnecting may succeed.
    static func terminal(_ error: any Error) -> Ending? {
        if error is SessionDeletionsNotServed { return .notServed }
        switch error {
        case ClientError.http(let code) where [400, 401, 403, 404, 410, 413, 426].contains(code): return .refused
        case ClientError.invalidPayload, ClientError.oversized, ClientError.incompatible, ClientError.incompatibleDaemon,
             ClientError.needsPairing, ClientError.invalidEndpoint: return .refused
        case is DecodingError: return .refused
        default: return nil
        }
    }
}

/// Remembers a bounded number of a server's most recent deletions so that
/// work begun before a deletion can't bring the session back (ADR 0089).
/// Session IDs are never reused, so only work in flight needs fencing. Work
/// marks the fence when it starts; when it finishes, a fence that no longer
/// covers the mark has forgotten deletions since, or was reset for another
/// server, and the work's result is discarded. A fence belongs to one
/// server: each fence, and each reset, starts a new epoch that no earlier
/// mark covers.
public struct DeletionFence: Sendable {
    /// How many deletions are remembered.
    public static let capacity = 1024

    /// The fence as some work started.
    public struct Mark: Equatable, Sendable {
        fileprivate let epoch: UUID
        fileprivate let recorded: UInt64
    }

    private let capacity: Int
    private var epoch = UUID()
    private var order: [String] = []
    private var members: Set<String> = []
    /// Deletions recorded, and those forgotten since.
    private var recorded: UInt64 = 0
    private var forgotten: UInt64 = 0

    public init(capacity: Int = DeletionFence.capacity) {
        self.capacity = max(1, capacity)
    }

    public var mark: Mark { Mark(epoch: epoch, recorded: recorded) }

    /// Forgets every deletion, as when the fence's server is pointed
    /// elsewhere; no mark taken before covers the fence after.
    public mutating func reset() {
        self = DeletionFence(capacity: capacity)
    }

    /// Records a deletion; false when it was already remembered.
    @discardableResult
    public mutating func record(_ id: String) -> Bool {
        guard members.insert(id).inserted else { return false }
        order.append(id)
        recorded += 1
        if order.count > capacity {
            members.remove(order.removeFirst())
            forgotten += 1
        }
        return true
    }

    /// Whether `id` is a remembered deletion.
    public func contains(_ id: String) -> Bool { members.contains(id) }

    /// Whether every deletion since `mark` is still remembered, so a result
    /// of work begun then can be filtered rather than discarded.
    public func covers(_ mark: Mark) -> Bool { mark.epoch == epoch && mark.recorded >= forgotten }
}
