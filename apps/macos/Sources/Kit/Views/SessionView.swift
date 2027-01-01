import KitConversationUI
import KitPresentation
import SwiftUI

struct SessionView: View {
    @Environment(\.mica) private var theme
    @Bindable var state: SessionStore
    @State private var latestOutOfView = false
    @State private var resumeRequest = 0
    @State private var reading = TranscriptReadingState()
    @State private var height: CGFloat = .infinity
    @Environment(\.transcriptFullWidth) private var fullWidth
    @Environment(\.transcriptSessionLink) private var sessionLink
    @Environment(\.transcriptToolContext) private var toolContext

    var body: some View {
        VStack(spacing: 0) {
            TranscriptReadingNavigation(state: reading)
            transcript
            // The interaction dock grows to half the pane, then scrolls.
            SessionComposerRegion(state: state, dockHeight: height / 2)
        }
        .background(theme.surface)
        .environment(\.openURL, .workspace(state.ui.workspace, beside: .conversation))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
    }

    private var transcript: some View {
        NativeTranscript(messages: state.messages,
                         hasHistory: state.hasEarlierHistory, historyLoading: state.historyLoading,
                         historyError: state.historyError, active: state.activity != nil,
                         presentation: state.ui.transcript, workspace: state.ui.workspace,
                         resumeRequest: resumeRequest, latestOutOfView: $latestOutOfView,
                         loadHistory: { state.loadHistory() }, theme: theme, attachmentClient: state.attachmentClient, attachmentSession: state.selectedID, reading: reading,
                         hasLoadedHistory: state.hasLoadedHistory, releaseHistory: { state.releaseLoadedHistory() },
                         historyReleaseDelay: state.historyReleaseDelay, fullWidth: fullWidth, draft: state.assistantDraft, draftID: state.assistantDraft.id,
                         sessionLink: sessionLink, toolContext: toolContext)
            .assistantDraftAccessibility(state.assistantDraft)
            .id(state.selectedID)
            .onChange(of: state.selectedID) { latestOutOfView = false }
            .overlay(alignment: .bottomTrailing) {
                if latestOutOfView || state.assistantDraft.finishing {
                    Button("Latest", icon: .arrowDown) { state.assistantDraft.skipCompletion(); resumeRequest += 1 }
                        .accessibilityLabel("Jump to latest")
                        .buttonStyle(MicaButtonStyle(compact: true)).padding(16)
                }
            }
    }
}

/// The Agent pane's composer, activity card, queued tray, and interaction
/// dock. Everything here addresses the parent session's conversation.
struct SessionComposerRegion: View {
    @Environment(\.mica) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var state: SessionStore
    /// The tallest the interaction dock may grow.
    var dockHeight: CGFloat = .infinity
    @State private var dockFocusRequest: UUID?
    var body: some View {
        let docked = state.dockedInteraction
        VStack(spacing: 8) {
            do {
                let line = state.unavailable ? nil : ActivityLine.resolve(
                    activity: docked == nil ? state.activity : nil,
                    compaction: state.compactionOperation.pending ? state.compactionOperation.title : nil,
                    retryAt: state.selected?.providerRetryAt,
                    retryAttempt: state.selected?.providerRetryCount,
                    startFailure: state.operations.startFailure,
                    stopFailure: state.operations.abortError,
                    shellFailure: state.bashOperation.pending ? nil : state.bashOperation.error,
                    shellRetryable: state.bashOperation.unresolved,
                    command: state.runningPluginCommand,
                    notice: state.notice)
                PendingActivityView(line: line, pacesThinking: true, retry: {
                    switch line {
                    case .failedToStop: state.abortRun()
                    case .shellFailed: state.retryBash()
                    default: state.send()
                    }
                }, dismiss: { state.bashOperation.dismissError() })
                .id(state.selectedID)
            }
            if let flow = docked {
                let workspace = state.ui.workspace
                // One dock for consecutive requests: the next one swaps in
                // place instead of remounting.
                SessionInteractionDock(flow: flow, pendingCount: max(1, state.interactions.count),
                                       takesFocus: false, maxHeight: dockHeight,
                                       focusRequest: dockFocusRequest,
                                       returnFocus: { state.ui.composerFocus += 1 },
                                       anyBrowser: state.authorizationListener.unavailable !== flow,
                                       signIn: { _ = state.openAuthorization(flow) }) {
                    state.finishInteraction(cancelled: $0, expected: flow)
                }
                    .environment(\.dictationSlot, nil)
                    // The authorization page's redirect answers the request,
                    .environment(\.openURL, .workspace(workspace, beside: .conversation) { [state] url in
                        url == flow.authorizationURL && state.openAuthorization(flow)
                    })
                    // and opens without a click when the request arrives.
                    .task(id: flow.requestID) { state.openAuthorizationOnce(flow) }
                    .frame(maxWidth: .infinity)
                    .transition(reduceMotion ? .opacity
                                : .asymmetric(insertion: .opacity.combined(with: .offset(y: 10)), removal: .opacity))
            }
            // The tray and composer share a border line, independently of the dock.
            VStack(spacing: -1) {
                queuedTray(joined: true)
                ComposerView(state: state, joinedTop: showsQueue, declineRequestID: state.interactions.first?.requestID,
                             focusDock: state.interactions.isEmpty ? nil : { dockFocusRequest = UUID() })
            }
            .layoutPriority(1)
            // A server that can't serve the session says so across the tab.
            if !state.isDemo && !state.unavailable && !state.offline && state.connectionState != .connected {
                HStack {
                    Text(state.connectionStatus).foregroundStyle(theme.muted)
                    Spacer()
                    Button("Reconnect") { state.attach() }.buttonStyle(MicaButtonStyle(compact: true))
                }.font(.kit(size: 12)).padding(.horizontal, 4)
            }
        }
        // While the server can't serve the session, the draft, its comments,
        // and a waiting question stay visible but can't be changed or sent.
        .disabled(state.offline)
        // The composer keeps its column whether or not the transcript fills the pane.
        .frame(maxWidth: TranscriptLayout.composerWidth)
        .padding([.horizontal, .bottom], 14)
        .frame(maxWidth: .infinity)
        .background(theme.surface)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: docked == nil)
    }

    private var showsQueue: Bool { !state.isDemo && (state.operations.queue?.count ?? 0) > 0 }

    @ViewBuilder private func queuedTray(joined: Bool) -> some View {
        if showsQueue, let queue = state.operations.queue {
            let operations = state.operations
            QueuedPromptsTray(queue: QueuedPrompts(queue), error: operations.queueError,
                              enabled: !state.unavailable && !operations.queuePending && !operations.sending && !operations.uncertain,
                              running: state.running,
                              edit: { state.changeQueue(.edit) }, clear: { state.changeQueue(.remove) },
                              sendNow: { state.changeQueue(.promote) }, joined: joined)
        }
    }
}

/// The session's background monitors, which run whichever panes are shown.
struct SessionMonitors: View {
    @Bindable var state: SessionStore
    var body: some View {
        let terminalDir = state.terminalDirectory
        Color.clear
            .accessibilityHidden(true)
            .task(id: "bash/\(state.serverID)/\(state.selectedID)/\(state.unavailable)") {
                if !state.unavailable { await state.monitorBash() }
            }
            .task(id: "terminal-warm/\(state.serverID)/\(state.selectedID)/\(terminalDir ?? "")") {
                guard let dir = terminalDir, !state.selectedID.isEmpty,
                      let client = state.catalogClient as? any TerminalClient else { return }
                try? await client.warmTerminal(session: state.selectedID, directory: dir)
            }
    }
}
