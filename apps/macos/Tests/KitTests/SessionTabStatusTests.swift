import Foundation
import Testing
@testable import Kit

@MainActor struct SessionTabStatusTests {
    private func model() -> SessionWindowModel {
        let ids = ["a", "b"].map { SessionIdentity(server: "local", session: $0) }
        return SessionWindowModel(id: UUID(), sessions: ids, selected: ids[0])
    }

    @Test func foldedGroupsOnlyMarkLiveActivity() {
        #expect(SessionTabStatus.mostUrgent([]) == nil)
        #expect(SessionTabStatus.mostUrgent([.idle, .idle]) == nil)
        #expect(SessionTabStatus.mostUrgent([.idle, .running]) == .running)
        #expect(SessionTabStatus.mostUrgent([.running, .awaitingResponse, .idle]) == .awaitingResponse)
    }

    @Test func idleTabsRecedeUnlessSelected() {
        let model = model()
        #expect(SessionTabStatusMarker.titleProminent(model.tabs[0], selected: true))
        #expect(!SessionTabStatusMarker.titleProminent(model.tabs[1], selected: false))
        model.openLauncher()
        #expect(!SessionTabStatusMarker.titleProminent(model.selectedTab, selected: true))
    }
}
