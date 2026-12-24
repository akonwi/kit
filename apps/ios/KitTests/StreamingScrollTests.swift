import KitClient
import KitPresentation
import SwiftUI
import Testing
import UIKit
@testable import Kit

@MainActor struct StreamingScrollTests {
    @MainActor @Observable final class Fixture {
        let draft = PacedAssistantDraft()
        let latest = TranscriptJump()
        var rows = [TranscriptMessage(id: "q", role: "user", text: "Explain this", tools: [])]
        var active = true
    }

    struct Screen: View {
        let fixture: Fixture
        var body: some View {
            NavigationStack {
                TranscriptList(messages: fixture.rows, active: fixture.active, draft: fixture.draft, latest: fixture.latest) { EmptyView() }
                    .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 120) }
            }
        }
    }

    @Test func completionBeforeOverflowKeepsOpeningAtTop() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let fixture = Fixture()
        window.rootViewController = UIHostingController(rootView: Screen(fixture: fixture))
        window.isHidden = false
        defer { window.isHidden = true; fixture.draft.reset() }
        func list(_ view: UIView) -> UICollectionView? {
            if let found = view as? UICollectionView { return found }
            for child in view.subviews { if let found = list(child) { return found } }
            return nil
        }
        try await Task.sleep(for: .milliseconds(300))
        let transcript = try #require(list(window))
        let text = String(repeating: "A paragraph about a long response.\n\n", count: 48)
        fixture.draft.receive(AssistantDraft(id: "m", text: text), generation: "a")
        try await Task.sleep(for: .milliseconds(200))
        let final = TranscriptMessage(id: "m", role: "assistant", text: text, tools: [])
        fixture.rows.append(final)
        fixture.active = false
        fixture.draft.complete(final, generation: "a")
        fixture.draft.stream.configuration = .init(interval: .milliseconds(25), phraseSize: 35, acceleration: 0)
        let deadline = ContinuousClock.now + .seconds(6)
        var previousHeight: CGFloat = 0
        for completed in [false, true] {
            while ContinuousClock.now < deadline {
                let height = transcript.visibleCells.map(\.bounds.height).max() ?? 0
                if height > transcript.bounds.height && (fixture.draft.id == nil) == completed { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect((fixture.draft.id == nil) == completed)
            let reply = try #require(transcript.visibleCells.max { $0.bounds.height < $1.bounds.height })
            #expect(reply.bounds.height > max(previousHeight, transcript.bounds.height))
            previousHeight = reply.bounds.height
            #expect(fixture.latest.visible)
            #expect(abs(reply.frame.minY - transcript.contentOffset.y - transcript.adjustedContentInset.top) <= 10)
        }
        fixture.latest.jump()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!fixture.latest.visible)
        #expect(abs(transcript.contentSize.height + transcript.adjustedContentInset.bottom - transcript.bounds.maxY) < 2)
    }
}
