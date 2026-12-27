import AppKit
import KitClient
import SwiftUI

/// A terminal tab's pane: the shell, drawn edge to edge in the active Kit theme.
/// The terminal view mounts synchronously on Frame 0 while visible so focus,
/// cursor rendering, real grid dimensions, and type-ahead input are active
/// immediately while the shell attaches.
struct TerminalPane: View {
    @Environment(\.mica) private var theme
    let workspace: WorkspaceState
    let tab: TerminalTab
    var client: (any TerminalClient)?
    var sessionID: String?

    var body: some View {
        let pane = WorkspacePane.terminal(tab.id)
        let visible = workspace.isVisible(pane)
        ZStack {
            theme.surface
            if let failure = tab.failure {
                BrowserFailureView(failure: BrowserFailure(title: "Can’t open a terminal", detail: failure, retry: nil)) {}
            } else if visible, let hosted = tab.prepareView(client: client, theme: theme) {
                LiveViewHost(view: hosted).workspaceFocusTarget(pane)
            }
        }
        .task(id: "\(visible)|\(sessionID ?? "")") {
            if visible {
                tab.bell = false
                _ = await tab.open(client: client, sessionID: sessionID, theme: theme)
            }
        }
        .onChange(of: theme, initial: true) {
            let typography = Typography.shared
            tab.update(theme: theme, fontFamily: typography.monoFamily, fontSize: typography.monoSize)
        }
    }
}
