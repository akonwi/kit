import KitPresentation
import KitStreamingMarkdown
import KitTranscript
import SwiftUI

struct AssistantDraftRow: View {
    let draft: PacedAssistantDraft

    var body: some View {
        KitStreamingMarkdownView(stream: draft.stream, placeholderAnimated: true, richFadeMS: 320)
            .allowsHitTesting(false)
            .assistantDraftStatus()
    }
}
