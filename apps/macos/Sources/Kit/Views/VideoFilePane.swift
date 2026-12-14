import AVKit
import KitClient
import KitConversationUI
import SwiftUI

/// The existing File tab for a workspace or server-host MP4. Hidden retained
/// panes release the player and its private copy instead of playing audio.
struct VideoFilePane: View {
    @Environment(\.mica) private var theme
    let state: SessionStore
    let pane: WorkspacePane
    let path: String
    let host: Bool

    @State private var file: VideoPlaybackFile?
    @State private var player: AVPlayer?
    @State private var error: String?
    @State private var retry = 0

    private var visible: Bool { state.ui.workspace.isVisible(pane) }
    private struct Request: Equatable {
        let refresh: Int
        let activity: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if host { LocationTag(location: .server) }
                if host {
                    Text(path).font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                Spacer()
                Button { retry += 1 } label: { IconView(.arrowClockwise, size: 12) }
                    .buttonStyle(.plain).accessibilityLabel("Refresh file").help("Refresh file")
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            Rule()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .workspaceFocusTarget(pane)
        .task(id: visible ? Request(refresh: retry, activity: state.ui.workspace.filePreviews.revision) : nil) {
            guard visible else { return }
            await load()
        }
        .onChange(of: visible) { _, shown in if !shown { clear() } }
        .onDisappear { clear() }
    }

    @ViewBuilder private var content: some View {
            if let player, file != nil {
                MacVideoPlayer(player: player)
                    .accessibilityIdentifier("file-video")
            } else if let error {
                VStack(spacing: 12) {
                    Text(error).foregroundStyle(theme.muted).multilineTextAlignment(.center)
                    Button("Retry") { retry += 1 }.buttonStyle(FormButtonStyle())
                }
                .padding(16)
            } else {
                HStack(spacing: 8) {
                    KitSpinner()
                    Text("Preparing video…").foregroundStyle(theme.muted)
                }
                .padding(16)
            }
    }

    private func clear() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        file = nil
    }

    private func load() async {
        error = nil
        guard !state.isDemo, let client = state.catalogClient as? any FileDownloadClient else {
            error = "Video is unavailable for this connection."
            return
        }
        do {
            let session = state.selectedID
            let target: FileDownloadTarget
            if host {
                target = .host(path: path)
            } else {
                let workspace = try await client.workspace(session)
                target = .workspace(id: workspace.workspaceId, path: path)
            }
            let file = try await VideoPlaybackFile.download(target, session: session, client: client)
            try Task.checkCancellation()
            guard visible else { return }
            clear()
            self.file = file
            player = file.makePlayer()
        } catch {
            guard !Task.isCancelled, visible else { return }
            self.error = (error as? any LocalizedError)?.errorDescription ?? "Couldn’t load video."
        }
    }
}

/// Use AppKit's player directly. This also links AVKit into the app: on macOS
/// SwiftUI's VideoPlayer can fail to load its AVPlayerView subclass when only
/// the SwiftUI overlay is linked.
struct MacVideoPlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player = nil
    }
}
