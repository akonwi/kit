import Foundation
import KitConversationUI
import Observation

/// Receives an authorization's redirect from whichever browser on this Mac
/// shows its page, by listening at the address the page returns to. One
/// request at a time; Kit's own browser receives its redirect without this.
@MainActor @Observable
final class AuthorizationListener {
    /// The request whose address couldn't be listened at, such as while
    /// another app does. Only Kit's browser can finish it.
    private(set) var unavailable: InteractionFlow?
    @ObservationIgnored private(set) var flow: InteractionFlow?
    @ObservationIgnored private var task: Task<Void, Never>?

    deinit { task?.cancel() }

    /// Listens for `flow`'s redirect until it arrives or `stop`. `received`
    /// gets it, at most once. Does nothing while already listening for it.
    func start(_ flow: InteractionFlow, received: @escaping @MainActor (URL) -> Void) {
        guard self.flow !== flow else { return }
        stop()
        guard let page = flow.authorizationURL, let address = flow.authorizationRedirect?.callback,
              let redirect = LoopbackRedirect(redirect: address, authorization: page) else { return }
        self.flow = flow
        task = Task { [weak self] in
            guard let receiver = try? await LoopbackRedirectReceiver.start(redirect) else {
                guard !Task.isCancelled, let self else { return }
                self.stop()
                self.unavailable = flow
                return
            }
            defer { receiver.stop() }
            let url = await receiver.received().flatMap { URL(string: $0) }
            guard !Task.isCancelled, let self else { return }
            self.stop()
            if let url { received(url) }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        flow = nil
        unavailable = nil
    }
}
