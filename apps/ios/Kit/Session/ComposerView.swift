import KitClient
import KitConversationUI
import KitDictation
import KitPresentation
import SwiftUI
import UIKit

/// Whether a request's sheet is up. It reopens only once it has finished
/// closing: closed again while it still was, SwiftUI never presents it again.
struct RequestSheet {
    private(set) var shown = false
    /// Whether it's on screen, or still leaving it.
    private var present = false

    mutating func show(_ wanted: Bool) {
        if !wanted { shown = false } else if !present { shown = true }
    }

    mutating func appeared() { present = true }

    /// The sheet has left the screen. It opens again if a request wants it.
    mutating func closed(wanted: Bool) {
        present = false
        shown = wanted
    }
}

/// The bottom of a session: the status line, then either the request the
/// session waits on, or the queued follow-ups and the glass capsule with its
/// one button.
struct ComposerBar: View {
    @Bindable var composer: SessionComposer
    let actions: SessionActions
    let interactions: SessionInteractions
    let feed: SessionFeed
    var latest: TranscriptJump? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Shows a comment in Changes or its file when its chip is tapped.
    var revealComment: ((FileAnnotation) -> Void)? = nil
    /// Which comments a chip tap can show from here.
    var revealable: (FileAnnotation) -> Bool = { $0.isDiff }
    /// Opens the session menu's actions from the command search. Without
    /// it, the composer has no command button.
    var commands: ComposerCommands? = nil
    /// Whether the field takes the keyboard while the session has no
    /// messages yet. A file screen leaves it down, to read the file.
    var focusesEmptySession = true
    let retryConnection: () -> Void
    @FocusState private var focused: Bool
    /// The command search, while it's open. The composer keeps it, so the
    /// session screen can close it from a tap outside.
    private var search: CommandSearchState? {
        get { composer.commandSearch }
        nonmutating set { composer.commandSearch = newValue }
    }
    @State private var recents: [String] = []
    @Environment(SessionDictation.self) private var dictations
    /// Stands in until the session's screen has set up its dictation.
    @State private var unattached = Dictation(engine: DictationSupport.engine)
    @State private var press = DictationPress()
    /// Dictated words are on their way. The strip stays until the server
    /// answers, so the words don't show in the field just before they go.
    @State private var sendingDictation = false
    @State private var attaching: AttachmentSource?
    @AppStorage(ComposerControlStyle.storageKey) private var controlStyle = ComposerControlStyle.hold

    // Several composers can be retained on the navigation stack. Only the
    // one on screen should react when Answer expands the shared request.
    @State private var visible = false
    /// Joins the request's sheet to its pill.
    @Namespace private var zoom
    private static let requestZoom = "request"
    private var showsPill: Bool { interactions.docked.map { interactions.collapsed || !$0.submitting } ?? false }
    private var showsRequest: Bool { visible && interactions.docked != nil && !interactions.collapsed }
    @State private var requestSheet = RequestSheet()

    /// The session's dictation, shared by its screens' composers so a
    /// recording keeps going on screens over the session.
    private var dictation: Dictation { dictations.dictation(for: feed.identity) ?? unattached }

    var body: some View {
        VStack(spacing: 8) {
            statusLine
            // It stays behind the open sheet, which grows out of it and
            // shrinks back into it. Once the sheet's answer is on its way
            // nothing waits, and the sheet shrinks into the composer.
            if let flow = interactions.docked, showsPill {
                CollapsedInteractionDock(flow: flow) { interactions.collapsed = false }
                    .matchedTransitionSource(id: Self.requestZoom, in: zoom) {
                        $0.clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                    }
                    .accessibilityHidden(!interactions.collapsed)
                    .transition(.opacity)
            }
            Group {
                // The capsule stays one view, so its field keeps the keyboard
                // as the search opens and closes.
                if let commands, search != nil {
                    CommandPanel(search: searchBinding, commands: catalog(commands), recents: recents, actions: actions,
                                 pick: pick, choose: choose)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .accessibilityAction(.escape) { closeSearch() }
                } else {
                    if let command = composer.command {
                        CommandHint(command: command)
                    }
                    if let output = composer.shell {
                        ShellHint(directory: feed.session?.cwd, output: output) { composer.shell = $0 }
                            .disabled(!composer.editable)
                    }
                    if let queue = composer.queue {
                        QueuedPromptsTray(queue: QueuedPrompts(queue), error: composer.operations.queueError,
                                          enabled: composer.queueEnabled, running: composer.running,
                                          edit: { composer.changeQueue(.edit) }, clear: { composer.changeQueue(.remove) },
                                          sendNow: { composer.changeQueue(.promote) })
                    }
                    CommentChips(composer: composer, reveal: revealComment, revealable: revealable)
                    DiagramChips(draft: composer.diagrams, enabled: composer.editable)
                    AttachmentStrip(composer: composer)
                }
                // The list gives way first, so the field stays above the keyboard.
                HStack(alignment: .bottom, spacing: 8) {
                    if let latest, latest.visible {
                        Button { latest.jump() } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(Theme.text)
                                .frame(width: 48, height: 48)
                                .contentShape(Circle())
                        }
                            .accessibilityLabel("Jump to latest")
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: Circle())
                            .padding(.vertical, 4)
                            .transition(.opacity)
                    }
                    capsule
                }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: latest?.visible)
                    .layoutPriority(1)
                    .onAppear {
                        dictations.composerAppeared(feed.identity)
                        press.adopt(recording: dictation.phase == .recording)
                    }
                    .onDisappear { dictations.composerDisappeared(feed.identity) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
        .animation(.snappy(duration: 0.2), value: composer.queue?.count)
        .animation(.snappy(duration: 0.2), value: composer.uploads.items.map(\.id))
        .animation(.snappy(duration: 0.2), value: composer.annotations.records.map(\.id))
        .animation(.snappy(duration: 0.2), value: composer.diagrams.items.map(\.id))
        .animation(.snappy(duration: 0.25), value: interactions.docked?.id)
        .animation(.snappy(duration: 0.2), value: search == nil)
        .animation(.snappy(duration: 0.2), value: composer.command)
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .onChange(of: showsRequest, initial: true) { _, showing in
            if showing { focused = false }
            requestSheet.show(showing)
        }
        .sheet(isPresented: requestPresentation, onDismiss: { requestSheet.closed(wanted: showsRequest) }) {
            if let flow = interactions.docked {
                SessionInteractionDock(flow: flow, interactions: interactions)
                    .id(flow.id)
                    .onAppear { requestSheet.appeared() }
                    .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationContentInteraction(.scrolls)
                    .navigationTransition(.zoom(sourceID: Self.requestZoom, in: zoom))
            }
        }
    }

    private var requestPresentation: Binding<Bool> {
        let requestID = interactions.docked?.id
        return Binding(get: { requestSheet.shown }, set: { showing in
            guard !showing, requestSheet.shown else { return }
            requestSheet.show(false)
            // Swiping down only hides the request, and never folds its replacement.
            if interactions.docked?.id == requestID { interactions.collapsed = true }
        })
    }

    // MARK: Status line

    /// One line above the capsule: the reconnect line, then a refusal, then
    /// what the session is doing. The dock says what it waits on.
    @ViewBuilder
    private var statusLine: some View {
        Group {
            if case .reconnecting = feed.connection {
                ReconnectLine(server: feed.identity.server, retry: retryConnection)
            } else if dictation.phase == .preparing(installing: true) {
                DictationReadyLine()
            } else if let problem = dictation.problem {
                DictationProblemLine(problem: problem, dismiss: dictation.dismissProblem)
            } else if let notice = composer.notice {
                NoticeLine(text: notice)
            } else if let notice = composer.commentNotice {
                NoticeLine(text: notice, dismiss: composer.annotations.acknowledgeUncertainty)
            } else if let notice = actions.notice {
                NoticeLine(text: notice.text, tone: notice.tone, dismiss: actions.dismissNotice)
            } else if interactions.docked != nil {
                EmptyView()
            } else if actions.compacting {
                ProgressLine(text: "Compacting context…")
            } else if let plugin = actions.runningPlugin {
                ProgressLine(text: "Running \(plugin)…")
            } else if actions.reload.pending {
                ProgressLine(text: "Reloading context…")
            } else if let session = feed.session, case .live = feed.connection, let activity = ActivityLine.Content(session) {
                ActivityLine(content: activity)
            }
        }
        .padding(.horizontal, 8)
    }

    // MARK: Capsule

    /// The field and the button at the end, whose menu has the attachment
    /// pickers and the commands. While dictating, a recording strip takes
    /// the field's place, and the mic stays where it was pressed.
    private var capsule: some View {
        let requestID = interactions.flows.first?.requestID
        let listening = dictation.phase == .recording || dictation.phase == .transcribing || sendingDictation
        // One session records at a time.
        let mic = dictation.isActive || (composer.canDictate && dictations.canStart(feed.identity))
        return HStack(alignment: .bottom, spacing: 4) {
            if listening {
                DictationStrip(dictation: dictation, hint: hint, sending: sendingDictation)
            } else {
                if dictation.isPreparing {
                    Button { dictation.cancel() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Theme.text)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel dictation")
                    .accessibilityIdentifier("dictation-cancel")
                } else if search != nil {
                    CommandButton(active: true, label: "Close commands") { closeSearch() }
                } else if let command = composer.command {
                    CommandButton(active: true, label: "Change command") { openSearch() }
                        .disabled(!composer.editable)
                    PickedCommandChip(name: command.name) { composer.command = nil }
                        .disabled(!composer.editable)
                } else if composer.shell != nil {
                    ShellChip { composer.shell = nil }
                        .disabled(!composer.editable)
                }
                TextField(placeholder, text: search == nil ? $composer.draft : searchText, axis: .vertical)
                    .font(composer.shell == nil ? .system(size: 17) : .system(size: 16, design: .monospaced))
                    .foregroundStyle(composer.editable ? Theme.text : Theme.muted)
                    .lineLimit(1...6)
                    .focused($focused)
                    .disabled(!composer.editable || dictation.isActive)
                    .padding(.vertical, 9)
                    .padding(.leading, leadingButton ? 0 : 10)
                    .accessibilityIdentifier("composer")
                    .contentShape(Rectangle())
                    .onTapGesture { focused = true }
            }
            if search != nil {
                Button { closeSearch() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 40, height: 40)
                        .background(Theme.hover, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close commands")
                .accessibilityIdentifier("command-close")
            } else {
                ComposerControl(style: controlStyle,
                                main: .resolve(dictating: dictation.isActive, micInSendSlot: mic && composer.dictatesInSendSlot,
                                               action: composer.action),
                                more: more(mic: mic), dictation: dictation, press: $press,
                                send: { composer.send(declineInteractionID: requestID) },
                                stop: composer.stop, sendDictation: { sendDictation($0, declining: requestID) })
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(minHeight: 56)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .matchedTransitionSource(id: showsPill ? "composer" : Self.requestZoom, in: zoom) {
            $0.clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
        .modifier(AttachmentPickers(composer: composer, source: $attaching))
        .onChange(of: dictation.isActive) { _, active in
            if active { focused = false }
        }
        .onChange(of: dictation.phase == .recording) { _, recording in
            if recording, press.mode == .none { press.adopt(recording: true) }
        }
        .onChange(of: composer.keyboardDismissals) { focused = false }
        // The field binds the draft itself: a focused field ignores a value a
        // custom binding changes under it, as when ! becomes the shell chip.
        .onChange(of: composer.draft) { _, text in
            guard composer.typed(text) else { return }
            // Typing hides the last action's notice.
            actions.dismissNotice()
            dictation.dismissProblem()
            composer.bash.dismissError()
            if text.hasPrefix("!") { composer.takeShellPrefix() }
        }
        // Sent or refused: a refused message's words are in the field to fix.
        // Commands wait while a send is unanswered.
        .onChange(of: composer.editable) { _, editable in
            if editable { sendingDictation = false } else { search = nil }
        }
        // A session with nothing in it yet, such as one just started, waits for its first message.
        .onChange(of: feed.session?.messages.isEmpty, initial: true) { _, empty in
            if focusesEmptySession, empty == true, interactions.docked == nil, composer.draft.isEmpty, composer.editable {
                focused = true
            }
        }
    }

    /// Whether a button sits before the field: ✕ while the mic gets ready,
    /// the command button while a command is open, or the shell chip.
    private var leadingButton: Bool {
        dictation.isPreparing || search != nil || composer.command != nil || composer.shell != nil
    }

    /// The control's menu. Dictate is there while the mic isn't the main
    /// action but could start.
    private func more(mic: Bool) -> ComposerMore {
        let requestID = interactions.flows.first?.requestID
        let dictate: (() -> Void)? = mic && !composer.dictatesInSendSlot && !dictation.isActive
            ? { DictationTap(dictation: dictation, press: $press, send: { sendDictation($0, declining: requestID) }).tap() }
            : nil
        // A shell command takes no attachments or picked command.
        let shell = composer.shell != nil
        return ComposerMore(
            dictate: dictate,
            canAttach: composer.editable && composer.attachmentRoom > 0 && !shell,
            hasCamera: UIImagePickerController.isSourceTypeAvailable(.camera),
            attach: { attaching = $0 },
            commands: commands != nil && composer.editable && !shell ? { openSearch() } : nil,
            shell: composer.editable && !shell && composer.canStartShell
                ? { composer.startShell(); focused = true } : nil)
    }

    // MARK: Commands

    private var placeholder: String {
        if search != nil { return search?.page == .commands ? "Search commands" : "Search" }
        if let command = composer.command { return CommandHint.placeholder(command) }
        if composer.shell != nil { return "Command" }
        // The same behind the open sheet, so the bar stays still as it folds.
        if showsPill { return "Or reply instead…" }
        return "Ask Kit…"
    }

    /// The field types the search while it's open.
    private var searchText: Binding<String> {
        Binding {
            search?.query ?? ""
        } set: { text in
            // Return picks the first row; the field is multiline.
            if text.contains("\n") {
                search?.query = text.replacingOccurrences(of: "\n", with: "")
                pickFirst()
            } else {
                search?.query = text
            }
        }
    }

    private var searchBinding: Binding<CommandSearchState> {
        Binding { search ?? CommandSearchState() } set: { search = $0 }
    }

    private func catalog(_ commands: ComposerCommands) -> [SessionCommand] {
        let session = composer.latest
        let state = CommandState(
            changes: commands.changes, model: actions.modelName, modelLocked: actions.modelLockedReason,
            thinking: SessionContext.thinkingName(actions.thinking), hasThinking: !actions.thinkingLevels.isEmpty,
            thinkingLocked: actions.thinkingLockedReason, contextPercent: session.flatMap(SessionContext.init)?.percent,
            compactUnavailable: actions.compactionUnavailableReason, live: actions.live,
            forkUnavailable: actions.forkUnavailableReason, folderUnavailable: actions.folderUnavailableReason,
            reloadUnavailable: actions.reloadUnavailableReason,
            pluginUnavailable: actions.pluginUnavailableReason, scratchpad: !actions.temporary)
        return CommandCatalog.commands(state, prompts: session?.promptCommands ?? [], plugins: session?.pluginCommands ?? [])
    }

    private func openSearch() {
        recents = CommandRecents().ids
        search = CommandSearchState()
        focused = true
    }

    private func closeSearch() {
        search = nil
    }

    private func pickFirst() {
        guard let search, let commands else { return }
        switch search.page {
        case .commands:
            let rows = CommandCatalog.sections(catalog(commands), query: search.query, recents: recents).flatMap(\.rows)
            if let first = rows.first(where: { $0.unavailableReason == nil }) { pick(first) }
        case .models, .thinking:
            break
        }
    }

    /// Runs a built-in or a plugin command without an argument, opens the
    /// model or thinking choices, or puts a command that takes text in a chip.
    private func pick(_ command: SessionCommand) {
        guard command.unavailableReason == nil, let commands else { return }
        switch command.kind {
        case .builtIn(.model):
            search = CommandSearchState(page: .models)
            return
        case .builtIn(.thinking):
            search = CommandSearchState(page: .thinking)
            return
        default: break
        }
        CommandRecents().record(command.id)
        search = nil
        switch command.kind {
        case .builtIn(let builtIn):
            focused = false
            commands.perform(builtIn)
        case .prompt(let prompt):
            composer.command = .prompt(prompt)
        case .plugin(let plugin) where command.takesArgument:
            composer.command = .plugin(plugin)
        case .plugin(let plugin):
            focused = false
            actions.runPlugin(plugin, args: "")
        }
    }

    /// Applies a model or thinking level, unless it locked while the page was open.
    private func choose(_ choice: CommandPanel.Choice) {
        switch choice {
        case .model(let id):
            guard actions.modelLockedReason == nil else { return }
            CommandRecents().record(SessionCommand(kind: .builtIn(.model), title: "").id)
            actions.changeModel(id)
        case .thinking(let level):
            guard actions.thinkingLockedReason == nil else { return }
            CommandRecents().record(SessionCommand(kind: .builtIn(.thinking), title: "").id)
            actions.changeThinking(level)
        }
        search = nil
    }

    private func sendDictation(_ text: String, declining requestID: String?) {
        actions.dismissNotice()
        sendingDictation = true
        composer.sendDictation(text, declineInteractionID: requestID)
        // It didn't go, such as while offline; the words wait in the field.
        if composer.editable { sendingDictation = false }
    }

    /// What the recording strip suggests: ↑ for a tapped recording, sliding
    /// to cancel for a held one.
    private var hint: DictationStrip.Hint {
        if press.mode == .tap { return .send }
        return press.cancelArmed ? .letGoToCancel : .slide
    }
}

// MARK: Lines

private struct ReconnectLine: View {
    let server: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            KitSpinner().foregroundStyle(Theme.warning)
                // The text beside it says what's happening.
                .accessibilityHidden(true)
            Text("Reconnecting to \(server)…")
                .font(.system(size: 14))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button("Retry now", action: retry)
                .font(.system(size: 14))
                .foregroundStyle(Theme.accent)
        }
        .frame(height: 30)
    }
}

/// Why the last send, stop, or queue change didn't happen.
struct NoticeLine: View {
    let text: String
    var tone = SessionActions.Notice.Tone.danger
    /// Shows a close button when set.
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: tone == .danger ? "exclamationmark.circle.fill" : "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(color)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .frame(minHeight: 30)
        .accessibilityElement(children: .combine)
    }

    private var color: Color { tone == .danger ? Theme.danger : Theme.muted }
}

/// Shown while the session's context is compacted or reloaded, or a
/// plugin command runs.
private struct ProgressLine: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            KitSpinner().foregroundStyle(Theme.accent)
                // The text beside it says what's happening.
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(Theme.muted)
            Spacer(minLength: 0)
        }
        .frame(height: 30)
        .accessibilityElement(children: .combine)
    }
}
