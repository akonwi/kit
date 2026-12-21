import Foundation
import Observation

/// Keeps an answered request in the interaction dock for a moment after the
/// server accepts it. A plugin asking its next question within that window
/// replaces it in place, avoiding a jump in the bottom region.
@MainActor @Observable
public final class InteractionHold {
    public init() {}

    /// How long the dock waits for a next request before the dock disappears.
    public static let window: Duration = .milliseconds(300)

    /// The answered request still shown, in its sending state.
    public private(set) var flow: InteractionFlow?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var released: (() -> Void)?

    deinit { task?.cancel() }

    /// Shows `flow` until the window passes, then calls `released`.
    public func hold(_ flow: InteractionFlow, for window: Duration = InteractionHold.window,
              released: @escaping () -> Void) {
        task?.cancel()
        self.flow = flow
        self.released = released
        task = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled, let self, self.flow === flow else { return }
            self.release()
        }
    }

    /// Ends the hold now and removes the held dock.
    public func release() {
        guard flow != nil else { return }
        let released = self.released
        clear()
        released?()
    }

    /// Ends the hold because another
    /// request takes the dock or the session changed.
    public func clear() {
        task?.cancel()
        task = nil
        flow = nil
        released = nil
    }
}
