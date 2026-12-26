#if DEBUG || KIT_STREAMING_PLAYGROUND
import SwiftUI

struct PlaygroundTranscript: View {
    let player: StreamingPlayer
    @Environment(\.mica) private var theme
    @Environment(\.transcriptSessionLink) private var sessionLink
    @Environment(\.transcriptToolContext) private var toolContext
    @State private var presentation = TranscriptPresentationState()
    @State private var workspace = WorkspaceState(demo: false)
    @State private var resume = 0
    @State private var latest = false

    var body: some View {
        let id = "reply-\(player.revision)"
        let final = player.finished
        let history = PlaygroundConversation.history(phase: player.phase)
        let rows = final ? history + [TranscriptMessage(id: id, role: "assistant", text: player.reference, tools: [])] : history
        NativeTranscript(messages: rows, hasHistory: false, historyLoading: false, historyError: nil,
                         active: !final, presentation: presentation, workspace: workspace,
                         resumeRequest: resume, latestOutOfView: $latest, loadHistory: {}, theme: theme,
                         draftID: final || player.presentingHistory ? nil : id,
                         markdownImages: player.images,
                         previewRow: { AnyView(StreamingPreview(player: player)) },
                         measuredRow: { key, height, complete in
                             if key == "message:" + id { player.metrics.recordHeight(height, final: complete) }
                         }, sessionLink: sessionLink, toolContext: toolContext)
            .overlay(alignment: .bottomTrailing) {
                if latest || (player.document.ended && !final) {
                    Button("Latest", icon: .arrowDown) {
                        if player.document.ended && !final { player.skip() }
                        resume += 1
                    }.buttonStyle(MicaButtonStyle(compact: true)).padding(16)
                }
            }
    }
}
#endif
