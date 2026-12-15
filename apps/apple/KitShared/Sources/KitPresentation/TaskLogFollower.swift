import Foundation
import KitClient
import Observation

/// Follows a background task's log for a Log tab or screen (ADR 0091): it
/// reads from near the log's end when it starts, then onward from where the
/// last read ended, every half second once caught up, until the task has
/// settled and its log is read to the end. Following another task starts
/// the log over.
@MainActor @Observable
public final class TaskLogFollower {
    public private(set) var log = BackgroundTaskLogLines()
    /// Why the log couldn't be read, until a read succeeds.
    public private(set) var failure: String?
    /// Whether the log has been read to its end after the task settled.
    public private(set) var complete = false
    /// The task being followed.
    public private(set) var taskID: String?
    @ObservationIgnored private var reading: Task<Void, Never>?

    public static let pollInterval: Duration = .milliseconds(500)

    public init() {}

    /// Follows a task's log. Following the task already followed changes
    /// nothing unless reading stopped short of its end.
    public func follow(_ task: BackgroundTaskRecord?, session: String, client: (any BackgroundTaskClient)?) {
        guard let task, let client else { return }
        if task.id == taskID, reading != nil || complete { return }
        if task.id != taskID {
            stop()
            taskID = task.id
            log = BackgroundTaskLogLines()
            complete = false
            offset = 0
        }
        failure = nil
        let id = task.id
        let resuming: Int64? = offset == 0 ? nil : offset
        reading = Task { [weak self] in
            var offset = resuming ?? 0
            var opening = resuming == nil
            while !Task.isCancelled {
                do {
                    let chunk = try await client.readBackgroundTaskLog(session: session, id: id, offset: offset)
                    guard let self, !Task.isCancelled, self.taskID == id else { return }
                    // A long log opens near its end, from the first whole line.
                    if opening, chunk.nextOffset < chunk.size - BackgroundTaskLogLines.tailBytes {
                        opening = false
                        offset = chunk.size - BackgroundTaskLogLines.tailBytes
                        self.log.clip()
                        continue
                    }
                    opening = false
                    offset = chunk.nextOffset
                    self.offset = offset
                    let caughtUp = chunk.nextOffset >= chunk.size
                    let done = chunk.settled && caughtUp
                    self.log.append(chunk.data, complete: done)
                    self.failure = nil
                    if done {
                        self.complete = true
                        self.reading = nil
                        return
                    }
                    if caughtUp { try await Task.sleep(for: Self.pollInterval) }
                } catch is CancellationError {
                    return
                } catch {
                    guard let self, !Task.isCancelled, self.taskID == id else { return }
                    self.failure = error.localizedDescription
                    self.reading = nil
                    return
                }
            }
        }
    }

    /// Where the next read starts.
    @ObservationIgnored private var offset: Int64 = 0

    /// Stops reading; following the same task again resumes where it left
    /// off.
    public func stop() {
        reading?.cancel()
        reading = nil
    }

    /// The log's lines, with its unfinished last line.
    public var lines: [String] {
        log.pending.map { log.lines + [$0] } ?? log.lines
    }
}
