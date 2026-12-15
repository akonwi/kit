import Foundation
import KitClient

/// Lets go of a deleted session across the app (ADR 0089). The app's own
/// deletion and a server's notice both come here, in either order, so
/// letting go twice changes nothing. Windows, catalogs, and restoration
/// observe `kitSessionDeleted` for the session's server and close or forget
/// what they hold for it.
@MainActor enum SessionDeletionCleanup {
    static func letGo(_ identity: SessionIdentity) {
        SessionAttention.shared.forget(identity)
        _ = ForkFirstTurnFailures.shared.take(identity)
        NotificationCenter.default.post(name: .kitSessionDeleted, object: identity)
    }
}
