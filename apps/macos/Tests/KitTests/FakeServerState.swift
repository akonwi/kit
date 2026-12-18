import Foundation
import Synchronization

/// The state a fake server's responses share, and the replies waiting for
/// it to reach a condition. A waiting reply holds no thread: it is kept with
/// the state, under the same lock, and each change runs the replies it made
/// ready once the lock is released, so none is missed or run twice.
final class FakeServerState<State: Sendable>: Sendable {
    private struct Waiter: Sendable {
        let owner: ObjectIdentifier
        let ready: @Sendable (State) -> Bool
        let reply: @Sendable () -> Void
    }

    private let storage: Mutex<(state: State, waiters: [Waiter])>

    init(_ state: State) { storage = Mutex((state, [])) }

    /// Reads or changes the state, then runs the replies the change made ready.
    @discardableResult
    func withLock<Result: Sendable>(_ body: (inout State) -> Result) -> Result {
        let (result, ready) = storage.withLock { storage -> (Result, [Waiter]) in
            let result = body(&storage.state)
            let state = storage.state
            var ready: [Waiter] = []
            storage.waiters.removeAll { waiter in
                guard waiter.ready(state) else { return false }
                ready.append(waiter)
                return true
            }
            return (result, ready)
        }
        for waiter in ready { waiter.reply() }
        return result
    }

    /// Runs `reply` once `ready` holds, at once if it already does.
    func when(_ ready: @escaping @Sendable (State) -> Bool, for owner: AnyObject,
              reply: @escaping @Sendable () -> Void) {
        let now = storage.withLock { storage -> Bool in
            if ready(storage.state) { return true }
            storage.waiters.append(Waiter(owner: ObjectIdentifier(owner), ready: ready, reply: reply))
            return false
        }
        if now { reply() }
    }

    /// Forgets the replies `owner` was waiting to make, as when its request stops.
    func cancel(_ owner: AnyObject) {
        storage.withLock { $0.waiters.removeAll { $0.owner == ObjectIdentifier(owner) } }
    }
}

/// A fake response that answers its client on the thread that started
/// loading it, as URLProtocol's client expects, and stops answering once
/// loading stops. URLProtocol starts and stops loading on that thread, and a
/// delivery runs there too, so a stop and a delivery never overlap.
class FakeURLProtocol: URLProtocol, @unchecked Sendable {
    private final class Reply: NSObject {
        let run: @Sendable () -> Void
        init(_ run: @escaping @Sendable () -> Void) { self.run = run }
    }

    /// The client's thread and run loop mode, once loading starts. Replies
    /// made on other threads read them.
    private let clientLoop = Mutex<(thread: Thread, modes: [String])?>(nil)
    private let stopped = Mutex(false)

    /// Notes the client's thread. Subclasses call it first in `startLoading`.
    func startedLoading() {
        let mode = RunLoop.current.currentMode ?? .default
        clientLoop.withLock { $0 = (.current, [mode.rawValue]) }
    }

    /// Runs `reply` on the client's thread, unless loading has stopped.
    func onClientThread(_ reply: @escaping @Sendable () -> Void) {
        guard let loop = clientLoop.withLock({ $0 }) else { return }
        perform(#selector(run(_:)), on: loop.thread, with: Reply(reply), waitUntilDone: false, modes: loop.modes)
    }

    @objc private func run(_ reply: Reply) {
        guard !stopped.withLock({ $0 }) else { return }
        reply.run()
    }

    override func stopLoading() { stopped.withLock { $0 = true } }
}
