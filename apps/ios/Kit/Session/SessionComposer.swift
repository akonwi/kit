import Foundation
import KitClient
import KitMermaidScene
import Observation

/// The client a composer sends through: prompts and prompt commands, the
/// follow-up queue, aborts, attachment uploads, comments, and the snapshot
/// that settles an uncertain send.
typealias SessionSendClient = SessionMutationClient & PromptCommandClient & ComposerClient & AnnotationClient

/// The composer under one session's transcript: the draft, and what its one
/// button does with it. Sending, stopping, and queue changes go through the
/// shared `SessionOperations`, so the phone settles uncertain sends and queue
/// edits the way the Mac does.
@MainActor @Observable
final class SessionComposer {
    /// The button at the end of the capsule.
    enum Action: Equatable {
        /// Sends the draft, or queues it behind a running turn.
        case send(enabled: Bool)
        /// Stops the running shell command, from any client, or else the
        /// running turn. Shown while either runs and the draft is empty.
        case stop(enabled: Bool)
        /// Waiting on the server: a send whose answer hasn't come, or a stop
        /// whose run hasn't ended.
        case waiting
    }

    let session: String
    let operations = SessionOperations()
    private let client: any SessionSendClient

    var draft = "" {
        didSet {
            guard draft != oldValue else { return }
            noticeDismissed = true
            keep()
        }
    }
    /// The draft as the composer last put it itself, so a change the field
    /// makes can be told from it.
    @ObservationIgnored private var placed: String?

    /// Puts text in the draft other than by typing.
    func place(_ text: String) {
        placed = text
        draft = text
    }

    /// Whether the field typed the draft's change to `text`, rather than the
    /// composer putting it there.
    func typed(_ text: String) -> Bool {
        defer { placed = nil }
        return placed != text
    }

    /// Keeps the draft's words and uploaded attachments when they change, so
    /// they're there when the session opens again.
    @ObservationIgnored var draftChanged: ((KeptDraft) -> Void)? {
        didSet { if oldValue == nil, draftChanged != nil { watchUploads() } }
    }
    /// Attachments that came back with queued messages moved into the draft,
    /// or with a kept draft. They go out again with the next send.
    private(set) var restoredAttachmentIDs: [String] = [] {
        didSet { if restoredAttachmentIDs != oldValue { keep() } }
    }
    /// The restored attachments' names, once the server has said.
    private(set) var restoredNames: [String: String] = [:]
    /// Files attached to the draft, each uploading as soon as it's added.
    let uploads = ComposerAttachments()
    /// Comments on the session's changes, sent with the next message.
    let annotations = AnnotationState()
    /// Comments on parts of the transcript's diagrams, sent as text after
    /// the next message's.
    let diagrams = DiagramAnnotationDraft()
    /// The diagram comments in the message being sent, removed once the
    /// server has it.
    private var diagramsSent: [UUID] = []
    /// The session's model name, for saying it can't take images.
    var modelName: @MainActor () -> String = { "" }
    /// Whether the session's stream is live. Nothing is sent without it.
    var live = false
    private(set) var latest: SessionExcerpt?
    /// How many messages and prompt commands this composer has sent. The
    /// session screen follows the end when it changes.
    private(set) var sends = 0
    /// Set when the draft changes after a refusal, which hides the refusal.
    private var noticeDismissed = false

    /// A command picked from the command search, shown as a chip before the
    /// draft. The draft is what it runs with.
    enum PickedCommand: Equatable {
        case prompt(PromptCommand)
        case plugin(PluginCommand)

        var name: String {
            switch self {
            case .prompt(let command): command.name
            case .plugin(let command): command.localID
            }
        }
    }

    var command: PickedCommand? {
        didSet { if command != oldValue { noticeDismissed = true } }
    }

    /// Whether the agent sees a shell command's output: a command typed
    /// after ! goes into its context, one after !! doesn't.
    enum ShellOutput: Equatable {
        case seen
        case hidden

        var prefix: String { self == .seen ? "!" : "!!" }
    }

    /// Set while the draft is a shell command, shown as a chip before it.
    var shell: ShellOutput? {
        didSet {
            guard shell != oldValue else { return }
            noticeDismissed = true
            keep()
        }
    }
    /// The shell commands this composer starts, and what it knows of the
    /// session's others, until the stream shows them.
    let bash = BashOperation()
    /// The command search, while it's open over the composer.
    var commandSearch: CommandSearchState?
    /// Counts closes from outside the composer, which drop the keyboard too.
    private(set) var keyboardDismissals = 0

    /// Closes the command search from outside the composer, and the keyboard with it.
    func dismissCommandSearch() {
        commandSearch = nil
        keyboardDismissals += 1
    }
    /// Runs a plugin command with its argument. Set by the session screen.
    @ObservationIgnored var runPlugin: (@MainActor (PluginCommand, String) -> Void)?
    /// Why a plugin command can't run now.
    @ObservationIgnored var pluginUnavailable: @MainActor () -> String? = { nil }

    init(session: String, client: any SessionSendClient) {
        self.session = session
        self.client = client
    }

    /// Takes in each snapshot the session's stream delivers.
    func reconcile(_ snapshot: SessionExcerpt) {
        latest = snapshot
        for row in snapshot.messages { if let execution = row.bash { bash.record(execution) } }
        if stoppingShell != snapshot.activeBashID { stoppingShell = nil }
        operations.reconcile(snapshot)
        annotations.observe(snapshot.annotations ?? [])
    }

    // MARK: State

    var running: Bool { latest?.activeRunID != nil }
    /// The shell command running in the session, whichever client started
    /// it. This composer's own counts from the server's answer until the
    /// stream shows it.
    var shellRunning: String? {
        if let own = bash.active, !(latest?.messages.contains(where: { $0.bash?.id == own.id }) ?? false) {
            return own.id
        }
        return latest?.activeBashID
    }
    /// The shell command a stop was asked for, until the stream reports it
    /// settled.
    private var stoppingShell: String?
    /// The last shell error came from a stop rather than a start.
    private var shellStopFailed = false
    private var hasContent: Bool {
        command != nil || shell != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !restoredAttachmentIDs.isEmpty
            || !uploads.items.isEmpty || !annotations.records.isEmpty || !diagrams.isEmpty
    }
    /// The model's name when the session's model accepts no images.
    var imageRejectingModel: String? {
        guard let inputs = latest?.inputs, !inputs.contains("image") else { return nil }
        return modelName()
    }
    /// Attached images the model can't take. They hold the send until removed.
    var hasRejectedImages: Bool { imageRejectingModel != nil && uploads.items.contains(where: \.isImage) }
    /// How many more files the draft can take.
    var attachmentRoom: Int { max(0, 8 - uploads.items.count - restoredAttachmentIDs.count) }
    /// Whether the queue is held because its first message couldn't start.
    /// The server refuses new prompts until it is edited or cleared.
    var held: Bool { operations.queue?.admissionFailure != nil }
    /// The queue to show above the capsule, when there is one.
    var queue: FollowUpState? { operations.queue.flatMap { $0.count > 0 ? $0 : nil } }

    var action: Action {
        if operations.sending || operations.uncertain || bash.pending { return .waiting }
        if let shell = shellRunning, !hasContent {
            return stoppingShell == shell ? .waiting : .stop(enabled: live)
        }
        if running && !hasContent {
            return operations.abortingRun == nil ? .stop(enabled: live) : .waiting
        }
        if shell != nil {
            // One shell command runs at a time.
            return .send(enabled: live && shellRunning == nil
                         && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        return .send(enabled: live && hasContent && !held && !operations.queuePending
                     && uploads.ready && !hasRejectedImages)
    }

    /// Whether the draft can change. It can't while its send is unanswered.
    var editable: Bool { !operations.sending && !operations.uncertain && !bash.pending }

    /// Whether the mic shows: the draft is a message with no words, and can change.
    var canDictate: Bool { editable && shell == nil && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Whether the mic takes Send's slot, with nothing to send or stop.
    /// Otherwise, while Stop shows, or Send for attachments and comments,
    /// Dictate is in the composer's menu.
    var dictatesInSendSlot: Bool { canDictate && !hasContent && !running && shellRunning == nil }

    /// Whether the queue's Edit and Clear can act.
    var queueEnabled: Bool { live && editable && !operations.queuePending }

    /// What went wrong with a comment, while no comment box is open to say.
    var commentNotice: String? { annotations.editor == nil ? annotations.error : nil }

    /// What went wrong with the last send, stop, or queue change, shown in
    /// place of the activity line.
    var notice: String? {
        if case .failed(let reason) = operations.recovery {
            return "Couldn’t check whether the message was sent. \(reason)"
        }
        if !noticeDismissed {
            switch operations.submission {
            case .failed(let reason), .rejected(let reason): return "Didn’t send. \(reason)"
            default: break
            }
        }
        if let error = operations.abortError { return "Couldn’t stop. \(error)" }
        if !bash.pending, let error = bash.error { return (shellStopFailed ? "Couldn’t stop. " : "Didn’t run. ") + error }
        // With a queue, its tray shows the error instead.
        if queue == nil, let error = operations.queueError { return error }
        return nil
    }

    // MARK: Actions

    /// Sends the draft, runs the picked command with it, or runs a prompt
    /// command when the draft starts with one.
    func send() {
        guard case .send(enabled: true) = action else { return }
        noticeDismissed = false
        if let shell {
            runShell(shell)
            return
        }
        if let command {
            run(command)
            return
        }
        let id = session
        let attachments = ComposerAttachments.uniqueIDs(restoredAttachmentIDs + uploads.readyIDs)
        guard attachments.count <= 8 else {
            operations.reject("A message can contain up to eight attachments.")
            return
        }
        // Comments go with the message, as on the Mac.
        guard !annotations.pending, !annotations.uncertain, annotations.editor == nil else {
            operations.reject("Finish the comment you’re writing before sending.")
            return
        }
        let notes = annotations.records
        guard notes.count <= 64 else {
            operations.reject("A message can contain up to 64 comments.")
            return
        }
        guard !notes.contains(where: \.stale) else {
            operations.reject("The code under a comment changed. Select its lines again or delete it before sending.")
            return
        }
        let sent = SessionOperations.Draft(text: draft, notes: [:], attachmentIDs: attachments)
        let uncertain: @MainActor () -> Void = { [weak self] in self?.recover() }
        let acknowledged: @MainActor () -> Void = { [weak self] in self?.applyAcknowledgedDraft() }
        if let command = PromptCommand.invocation(draft) {
            guard (latest?.promptCommands ?? []).contains(where: { $0.name == command.name }) else {
                operations.reject("Unknown prompt command: /" + command.name)
                return
            }
            guard attachments.isEmpty, notes.isEmpty, diagrams.isEmpty else {
                operations.reject("Prompt commands do not accept attachments or comments.")
                return
            }
            sends += 1
            operations.submitCommand(client: client, session: id, input: .init(name: command.name, args: command.args),
                                     draft: sent, uncertain: uncertain, acknowledged: acknowledged)
            return
        }
        // Diagram comments go as text after the message's own.
        let text = DiagramAnnotationDraft.join(draft, diagrams.messageText())
        if uploads.hasVideo, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            operations.reject("Add text to send a video.")
            return
        }
        diagramsSent = diagrams.items.map(\.id)
        sends += 1
        operations.submit(client: client, session: id,
                          input: WirePromptInput(text: text, attachmentIds: attachments, annotationIds: notes.map(\.id)),
                          draft: sent, uncertain: uncertain, acknowledged: acknowledged)
    }

    /// Runs the picked command with the draft as its argument. Commands
    /// take no attachments or comments.
    private func run(_ command: PickedCommand) {
        guard !annotations.pending, !annotations.uncertain, annotations.editor == nil else {
            operations.reject("Finish the comment you’re writing before sending.")
            return
        }
        guard restoredAttachmentIDs.isEmpty, uploads.items.isEmpty, annotations.records.isEmpty, diagrams.isEmpty else {
            operations.reject("Commands don’t take attachments or comments.")
            return
        }
        let args = draft
        guard !args.contains("\0") else {
            operations.reject("A command’s text can’t contain a NUL character.")
            return
        }
        switch command {
        case .plugin(let plugin):
            guard args.utf8.count <= 64 * 1024 else {
                operations.reject("A plugin command’s text must fit within 64 KiB.")
                return
            }
            if let reason = pluginUnavailable() {
                operations.reject(reason)
                return
            }
            self.command = nil
            place("")
            runPlugin?(plugin, args)
        case .prompt(let prompt):
            // The same command, not another source's of the same name.
            guard (latest?.promptCommands ?? []).contains(where: { $0.name == prompt.name && $0.location == prompt.location }) else {
                operations.reject("\(prompt.name) is no longer available. Choose it again.")
                return
            }
            guard args.utf8.count <= 128 * 1024 else {
                operations.reject("A prompt command’s text must fit within 128 KiB.")
                return
            }
            sends += 1
            let sent = SessionOperations.Draft(text: args, notes: [:], attachmentIDs: [])
            operations.submitCommand(
                client: client, session: session, input: .init(name: prompt.name, args: args), draft: sent,
                uncertain: { [weak self] in self?.recover() },
                acknowledged: { [weak self] in
                    guard let self else { return }
                    if self.command == command { self.command = nil }
                    self.applyAcknowledgedDraft()
                })
        }
    }

    /// Makes a message that starts with ! a shell command, and one with !!
    /// one whose output the agent doesn't see. A lone ! typed into an empty
    /// shell command hides its output too.
    func takeShellPrefix() {
        if shell == nil, canStartShell, draft.hasPrefix("!") {
            let output: ShellOutput = draft.hasPrefix("!!") ? .hidden : .seen
            shell = output
            place(String(draft.dropFirst(output.prefix.count)))
        } else if shell == .seen, draft == "!" {
            shell = .hidden
            place("")
        }
    }

    /// Whether the server can run shell commands for this session.
    var runsShell: Bool { client is any BashClient }

    /// Whether the draft can become a shell command: it has no picked
    /// command, attachments, or comments, which a shell command can't take.
    var canStartShell: Bool {
        runsShell && command == nil && restoredAttachmentIDs.isEmpty && uploads.items.isEmpty
            && annotations.records.isEmpty && diagrams.isEmpty
    }

    /// Starts the draft as a shell command, from the composer's menu.
    func startShell() {
        guard shell == nil, canStartShell else { return }
        shell = .seen
    }

    /// The text of a kept draft as a message: a shell command's ! goes, so
    /// what's added to it doesn't run.
    static func messageText(_ kept: String) -> String {
        kept.hasPrefix("!!") ? String(kept.dropFirst(2)) : kept.hasPrefix("!") ? String(kept.dropFirst()) : kept
    }

    /// Adds what was shared from another app. A shell command becomes a
    /// message first, so the shared text doesn't run.
    func receive(sharedText text: String, attachmentIDs: [String]) {
        shell = nil
        place(SharedItem.join(draft, text))
        restoredAttachmentIDs = ComposerAttachments.uniqueIDs(restoredAttachmentIDs + attachmentIDs)
    }

    /// Runs the draft in the session's folder. Shell commands take no
    /// attachments or comments.
    private func runShell(_ output: ShellOutput) {
        guard let bash = client as? any BashClient else { return }
        guard restoredAttachmentIDs.isEmpty, uploads.items.isEmpty, annotations.records.isEmpty, diagrams.isEmpty else {
            operations.reject("Shell commands don’t take attachments or comments.")
            return
        }
        let text = output.prefix + draft
        shellStopFailed = false
        let operation = self.bash, session = session, anchor = latest?.messages.last?.id
        sends += 1
        Task { [weak self] in
            await operation.submit(text, session: session, client: bash, after: anchor) { sent in
                guard let self, self.shell.map({ $0.prefix + self.draft }) == sent else { return }
                self.shell = nil
                self.place("")
            }
        }
    }

    /// Settles a shell command whose start went unanswered, until it has.
    func resolveShell() async {
        guard let bash = client as? any BashClient else { return }
        while !Task.isCancelled {
            if self.bash.unresolved {
                await self.bash.resolve(session: session, client: bash) { [weak self] sent in
                    guard let self, self.shell.map({ $0.prefix + self.draft }) == sent else { return }
                    self.shell = nil
                    self.place("")
                }
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    /// Sends dictated words with the attachments and comments waiting. The
    /// mic shows only while the draft has no words, so they replace it. If
    /// the message can't go, the words stay in the draft.
    func sendDictation(_ text: String) {
        place(text)
        send()
    }

    /// Attaches a file's bytes; it uploads at once.
    func attach(filename: String, data: Data) {
        uploads.add(filename: filename, data: data, client: client, session: session,
                    imageRejectingModel: { [weak self] in self?.imageRejectingModel })
    }

    /// Attaches a file the user picked; it uploads at once.
    func attach(url: URL) {
        uploads.add(url: url, client: client, session: session,
                    imageRejectingModel: { [weak self] in self?.imageRejectingModel })
    }

    /// Deletes a comment before it's sent.
    func removeComment(_ note: FileAnnotation) {
        let client = client, id = session
        Task { await annotations.remove(client: client, session: id, id: note.id) }
    }

    /// Uploads a file again after it failed.
    func retryUpload(_ id: UUID) {
        uploads.retry(id, client: client, session: session)
    }

    /// What's kept of the draft: its words and the attachments uploaded for it.
    var kept: KeptDraft {
        KeptDraft(text: (shell?.prefix ?? "") + draft, attachmentIDs: ComposerAttachments.uniqueIDs(restoredAttachmentIDs + uploads.readyIDs))
    }

    /// Puts a kept draft back: its words, as a shell command if it was one,
    /// and its attachments as ones attached before.
    func restore(kept: KeptDraft) {
        place(kept.text)
        takeShellPrefix()
        restoredAttachmentIDs = ComposerAttachments.uniqueIDs(restoredAttachmentIDs + kept.attachmentIDs)
    }

    private func keep() {
        draftChanged?(kept)
    }

    /// Keeps the draft again whenever an upload finishes or goes.
    private func watchUploads() {
        withObservationTracking { _ = uploads.readyIDs } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.keep()
                self.watchUploads()
            }
        }
    }

    /// Drops a restored attachment from the draft.
    func removeRestored(_ id: String) {
        restoredAttachmentIDs.removeAll { $0 == id }
    }

    /// Asks the server for the restored attachments' names.
    func loadRestoredNames() async {
        let ids = restoredAttachmentIDs.filter { restoredNames[$0] == nil }
        guard !ids.isEmpty, let result = try? await client.resolveAttachments(session, ids: ids) else { return }
        for info in result.attachments ?? [] { restoredNames[info.id] = info.filename }
        for id in result.missingAttachmentIds ?? [] { restoredNames[id] = "Attachment unavailable" }
    }

    /// Stops the running shell command, which takes precedence, or else the
    /// running turn.
    func stop() {
        guard case .stop(enabled: true) = action else { return }
        if let shell = shellRunning {
            guard let client = client as? any BashClient else { return }
            stoppingShell = shell
            shellStopFailed = false
            let operation = bash, session = session
            Task { [weak self] in
                await operation.abort(session: session, id: shell, client: client)
                guard let self, operation.error != nil else { return }
                self.shellStopFailed = true
                if self.stoppingShell == shell { self.stoppingShell = nil }
            }
            return
        }
        guard let run = latest?.activeRunID else { return }
        operations.abort(client: client, session: session, turn: run)
    }

    /// Edits, clears, or sends the queue now. Edit moves the queued messages
    /// in front of the draft.
    func changeQueue(_ change: SessionOperations.QueueAction) {
        guard queueEnabled else { return }
        if change == .promote, !running { return }
        operations.changeQueue(change, client: client, session: session) { [weak self] messages in
            guard let self else { return }
            let text = messages.map(\.text).joined(separator: "\n\n")
            self.place([text, self.draft].filter { !$0.isEmpty }.joined(separator: "\n\n"))
            var ids = self.restoredAttachmentIDs
            for id in messages.flatMap({ $0.attachmentIds ?? [] }) where !ids.contains(id) { ids.append(id) }
            self.restoredAttachmentIDs = ids
        }
    }

    /// Puts a fork's first message that couldn't start back in the draft,
    /// with the failure shown like any failed send.
    func restore(failedFork failure: ForkFirstTurnFailures.Failure) {
        if draft.isEmpty { place(failure.message) }
        operations.fail(failure.error)
        noticeDismissed = false
    }

    /// Asks again whether an unanswered send reached the server.
    func recover() {
        let client = client, id = session
        operations.recover { try await client.snapshot(id) }
    }

    /// Clears what was sent from the draft, unless it changed meanwhile.
    private func applyAcknowledgedDraft() {
        guard let sent = operations.acknowledgedDraft else { return }
        if draft == sent.text { place("") }
        restoredAttachmentIDs.removeAll { sent.attachmentIDs.contains($0) }
        uploads.acknowledge(sent.attachmentIDs)
        diagrams.acknowledge(diagramsSent)
        diagramsSent = []
        operations.consumeAcknowledgedDraft()
    }
}
