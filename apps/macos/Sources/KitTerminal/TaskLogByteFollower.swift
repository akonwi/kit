import Foundation
import KitClient
import Observation

/// macOS-local background task log follower that streams raw server log bytes
/// through `DisplayOnlyANSIStream` into a `TerminalVtGrid`.
///
/// Kept in `apps/macos` rather than `KitShared` so the iPhone app is unaffected.
/// Addresses session/task reset semantics and bounded transient retry backoff.
@MainActor @Observable
public final class TaskLogByteFollower {
    /// Incremented whenever the follower resets for a different session/task
    /// or clears when task/client becomes nil.
    private(set) var generation: UInt64 = 0
    /// Whether earlier output was omitted because the log exceeded `tailBytes`.
    public private(set) var clipped = false
    /// Why the last read failed, cleared on the next successful read.
    public private(set) var failure: String?
    /// Whether the task has settled and all bytes through EOF have been read.
    public private(set) var complete = false
    /// Whether any displayable bytes have been delivered for the current task.
    public private(set) var hasOutput = false

    private(set) var sessionID: String?
    private(set) var taskID: String?

    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var offset: Int64 = 0
    @ObservationIgnored private var filter = DisplayOnlyANSIStream(deferTrailingNewline: true)
    @ObservationIgnored private var skippingPartialLine = false
    @ObservationIgnored private var onBytes: (([UInt8], UInt64) -> Void)?
    /// Bounded replay buffer so a view mounted/remounted after reads started
    /// immediately receives previously delivered output for the active task.
    @ObservationIgnored private var retainedBytes: [UInt8] = []

    static let tailBytes: Int64 = 256 * 1024
    static let maxRetainedBytes: Int = 512 * 1024
    static let pollInterval: Duration = .milliseconds(500)
    static let retryIntervals: [Duration] = [
        .milliseconds(500),
        .seconds(1),
        .seconds(2),
        .seconds(4),
        .seconds(5)
    ]

    public init() {}

    func attachConsumer(_ consumer: @escaping ([UInt8], UInt64) -> Void) {
        onBytes = consumer
        if !retainedBytes.isEmpty {
            consumer(retainedBytes, generation)
        }
    }

    func detachConsumer() {
        onBytes = nil
    }

    /// Follows a task's log bytes. Passing a `nil` task or client cancels any
    /// active read and clears all stale output.
    public func follow(_ task: BackgroundTaskRecord?, session: String?, client: (any BackgroundTaskClient)?) {
        guard let task, let session, let client else {
            reset()
            return
        }
        if task.id == taskID, session == sessionID, reading != nil || complete {
            return
        }
        if task.id != taskID || session != sessionID {
            stop()
            sessionID = session
            taskID = task.id
            offset = 0
            clipped = false
            complete = false
            hasOutput = false
            failure = nil
            skippingPartialLine = false
            retainedBytes.removeAll(keepingCapacity: true)
            filter.reset()
            generation &+= 1
        } else {
            failure = nil
        }

        let currentGeneration = generation
        let id = task.id
        let resuming = offset > 0
        reading = Task { [weak self] in
            var currentOffset = self?.offset ?? 0
            var opening = !resuming
            var retryAttempt = 0

            while !Task.isCancelled {
                do {
                    let chunk = try await client.readBackgroundTaskLog(session: session, id: id, offset: currentOffset)
                    guard let self, !Task.isCancelled, self.generation == currentGeneration else { return }

                    retryAttempt = 0
                    self.failure = nil

                    // On initial open, jump near the end of very large logs.
                    if opening, chunk.nextOffset < chunk.size - Self.tailBytes {
                        opening = false
                        currentOffset = max(0, chunk.size - Self.tailBytes)
                        self.offset = currentOffset
                        self.clipped = true
                        self.skippingPartialLine = true
                        self.filter.reset()
                        continue
                    }
                    opening = false

                    let caughtUp = chunk.nextOffset >= chunk.size
                    let done = chunk.settled && caughtUp

                    // Validate contiguous range before advancing offset.
                    guard chunk.nextOffset >= chunk.offset else {
                        self.failure = "Invalid task log range"
                        self.reading = nil
                        return
                    }

                    currentOffset = chunk.nextOffset
                    self.offset = currentOffset

                    var dataToFilter = chunk.data
                    if self.skippingPartialLine {
                        if let afterNewline = DisplayOnlyANSIStream.afterFirstNewline(in: dataToFilter) {
                            self.skippingPartialLine = false
                            dataToFilter = afterNewline
                        } else if !done {
                            dataToFilter = Data()
                        } else {
                            self.skippingPartialLine = false
                        }
                    }

                    let displayBytes = self.filter.filter(dataToFilter, complete: done)
                    if !displayBytes.isEmpty {
                        self.hasOutput = true
                        self.retain(displayBytes)
                        self.onBytes?(displayBytes, currentGeneration)
                    }

                    if done {
                        self.complete = true
                        self.reading = nil
                        return
                    }
                    if caughtUp {
                        try await Task.sleep(for: Self.pollInterval)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard let self, !Task.isCancelled, self.generation == currentGeneration else { return }
                    self.failure = error.localizedDescription
                    let delay = Self.retryIntervals[min(retryAttempt, Self.retryIntervals.count - 1)]
                    retryAttempt += 1
                    do {
                        try await Task.sleep(for: delay)
                    } catch {
                        return
                    }
                }
            }
        }
    }

    /// Stops polling without discarding accumulated state so the same task can
    /// resume from the retained offset.
    public func stop() {
        reading?.cancel()
        reading = nil
    }

    /// Stops polling and clears all task state.
    func reset() {
        stop()
        sessionID = nil
        taskID = nil
        offset = 0
        clipped = false
        complete = false
        hasOutput = false
        failure = nil
        skippingPartialLine = false
        retainedBytes.removeAll(keepingCapacity: false)
        filter.reset()
        generation &+= 1
    }

    private func retain(_ bytes: [UInt8]) {
        retainedBytes.append(contentsOf: bytes)
        if retainedBytes.count > Self.maxRetainedBytes {
            retainedBytes.removeFirst(retainedBytes.count - Self.maxRetainedBytes)
        }
    }
}
