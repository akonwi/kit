import AppKit
import KitConversationUI
import KitMermaid
import KitPresentation
import KitTranscript
import SwiftUI

/// Native row reuse owns geometry; SwiftUI continues to own message presentation.
struct NativeTranscript: NSViewRepresentable {
    let messages: [TranscriptMessage]
    let hasHistory: Bool
    let historyLoading: Bool
    let historyError: String?
    let active: Bool
    let presentation: TranscriptPresentationState
    let workspace: WorkspaceState
    let resumeRequest: Int
    @Binding var latestOutOfView: Bool
    let loadHistory: () -> Void
    let theme: MicaTheme
    var attachmentClient: (any AttachmentClient)? = nil
    var attachmentSession = ""
    /// The pane showing this transcript; opened images split beside it.
    var pane = WorkspacePane.conversation
    var reading: TranscriptReadingState? = nil
    /// Whether pages loaded before the recent window can be released.
    var hasLoadedHistory = false
    var releaseHistory: () -> Void = {}
    /// How long the reader stays at the live bottom before loaded pages are released.
    var historyReleaseDelay: Duration = .seconds(30)
    /// Whether rows fill the pane rather than the reading column. See `TranscriptLayout`.
    var fullWidth = TranscriptLayout.fullWidthDefault
    var draft: PacedAssistantDraft? = nil
    var draftID: String? = nil
    var markdownImages: MarkdownImageResolver? = nil
    var previewRow: (() -> AnyView)? = nil
    var measuredRow: ((String, CGFloat, Bool) -> Void)? = nil
    /// What rows link to, and the tools they show. The view that shows the
    /// transcript reads them from its environment and passes them in: this
    /// representable's coordinator outlives the update, and reading its
    /// `@Environment` wrappers there only ever gave the defaults.
    var sessionLink: TranscriptSessionLink? = nil
    var toolContext = TranscriptToolContext()
    @AppStorage("interfaceFont") private var interfaceFont = ""
    @AppStorage("monoFont") private var monoFont = ""
    @AppStorage("interfaceFontSize") private var interfaceSize = 0.0
    @AppStorage("monoFontSize") private var monoSize = 0.0
    var typography: String { "\(interfaceFont)|\(monoFont)|\(interfaceSize)|\(monoSize)" }

    func makeCoordinator() -> NativeTranscriptCoordinator { NativeTranscriptCoordinator(self) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }
    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.receive(self) }
    static func dismantleNSView(_ view: NSScrollView, coordinator: NativeTranscriptCoordinator) { coordinator.stop() }
}

@MainActor final class NativeTranscriptCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = NativeTranscriptScrollView()
    let table = NSTableView()
    private var input: NativeTranscript
    private(set) var messages: [TranscriptMessage] = []
    private var liveGroups: Set<String> = []
    private var attachments: TranscriptAttachmentStore? {
        didSet {
            images = attachments.map(TranscriptImages.init(store:))
            videos = attachments.map(TranscriptVideos.init(store:))
        }
    }
    /// The galleries' sizes and tiles, over the attachment store.
    private var images: TranscriptImages?
    private var videos: TranscriptVideos?
    private var heights: [String: CGFloat] = [:]
    private var heightOrder: [String] = []
    private var stopped = false
    private var widthGeneration = 0
    private var follow = TranscriptScrollFollow()
    private var width: CGFloat = 0
    private var paneWidth: CGFloat = 0
    private var viewport: CGFloat = 0
    private var updating = false
    private var lastOutOfView = false
    private var typography = ""
    private var scrollObserver: NSObjectProtocol?
    private var insertionAnchor: Anchor?
    private var pendingMeasurements: [String: PendingMeasurement] = [:]
    private var measurementFlushQueued = false
    private(set) var indices: [String: Int] = [:]
    private var sections: [String: [TranscriptReadingSection]] = [:]
    private(set) var arrival: String?
    private var awaitingDraftCompletionHeight = false
    private var handledDraftOverflowID: String?
    /// Source messages behind the current rows. Unchanged leading messages
    /// keep their rows, so live updates do work proportional to the changed tail.
    private var source: [TranscriptMessage] = []
    private var historyRelease: Task<Void, Never>?
    /// The view's environment, copied while it is installed. Reading the
    /// view's `@Environment` wrappers later, as the table configures rows,
    /// warns that they are read outside a View and always gives the default.
    private var sessionLink: TranscriptSessionLink?
    private var toolContext = TranscriptToolContext()
    /// Shows the hand and an underline over links in the rows' text.
    let linkHover: TextLinkHover

    init(_ input: NativeTranscript) {
        self.input = input
        linkHover = TextLinkHover(color: NSColor(input.theme.accent))
        linkHover.linkActions = Self.linkActions(input, sessionLink: input.sessionLink)
        let store = input.attachmentClient.map { TranscriptAttachmentStore(client: $0, session: input.attachmentSession) }
        attachments = store
        images = store.map(TranscriptImages.init(store:))
        super.init()
        scroll.hasVerticalScroller = true
        scroll.useKitScrollers(input.theme)
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(input.theme.surface)
        table.headerView = nil
        // Transcript rows own their margins. Automatic/inset table styling adds
        // 16 points per side outside our viewport-sized column and shifts its center.
        table.style = .plain
        table.backgroundColor = NSColor(input.theme.surface)
        table.selectionHighlightStyle = .none
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.rowHeight = 90
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.autoresizingMask = [.width]
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("transcript"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.delegate = self
        table.dataSource = self
        scroll.documentView = table
        scroll.startWheelRouting()
        linkHover.attach(to: scroll)
        scroll.changed = { [weak self] in self?.viewportChanged() }
        scroll.retiled = { [weak self] in self?.reachUnderScroller() }
        scroll.userScrolled = { [weak self] in self?.userScrolled() }
        scroll.willScroll = { [weak self] event in
            guard let self else { return }
            self.insertionAnchor = nil
            self.arrival = nil
            self.awaitingDraftCompletionHeight = false
            // Unpin before AppKit lays out newly exposed rows during the gesture.
            if event.scrollingDeltaY > 0 {
                self.follow.userScrolled(distanceFromBottom: max(9, self.distanceFromBottom))
            }
        }
        scrollObserver = NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification,
            object: scroll, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.userScrolled() }
            }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { messages.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        heights[messages[row].id] ?? 90
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("message")
        let cell: NativeTranscriptCell
        if let existing = tableView.makeView(withIdentifier: identifier, owner: nil) as? NativeTranscriptCell {
            cell = existing
        } else {
            cell = NativeTranscriptCell()
            cell.identifier = identifier
        }
        configure(cell, row: row)
        return cell
    }

    private static func linkActions(_ input: NativeTranscript, sessionLink: TranscriptSessionLink?) -> TextLinkHover.LinkActions {
        .transcript(input.workspace, beside: input.pane, sessionLink: sessionLink)
    }

    /// The width under a legacy vertical scroller, which narrows the table
    /// but not the pane. Rows reach under it, so the reading column centres
    /// in the pane, in line with the composer, whichever scroller the
    /// system shows; the scroller sits in the right gutter.
    private var scrollerWidth: CGFloat {
        min(TranscriptLayout.gutter, max(0, scroll.frame.width - scroll.contentSize.width))
    }

    /// Rows reach under the scroller as soon as it changes, in the same
    /// layout pass, so the column never draws off centre.
    private func reachUnderScroller() {
        let width = scrollerWidth
        table.enumerateAvailableRowViews { rowView, _ in
            (rowView.view(atColumn: 0) as? NativeTranscriptCell)?.overhang = width
        }
    }

    private func configure(_ cell: NativeTranscriptCell, row: Int) {
        cell.overhang = scrollerWidth
        // The first rows are built at the pane's width as it is then; the
        // viewport's first report compares with it, so rows built at the
        // right width aren't built again.
        if paneWidth == 0 { paneWidth = scroll.frame.width }
        let message = messages[row]
        let generation = widthGeneration
        let token = UUID()
        cell.configuration = token
        let content: AnyView
        if message.id == Self.headerID {
            content = AnyView(header)
        } else if message.role == "assistant-draft", let preview = input.previewRow {
            content = preview()
        } else if message.role == "assistant-draft", let draft = input.draft {
            content = AnyView(AssistantDraftRow(draft: draft))
        } else {
            content = AnyView(NativeMessageRow(message: message, presentation: input.presentation,
                                               workspace: input.workspace, inProgress: liveGroups.contains(message.id),
                                               onSections: { [weak self, weak cell] values in
                DispatchQueue.main.async {
                    guard let self, !self.stopped, cell?.configuration == token else { return }
                    self.sections[message.id] = values
                    self.publishReadingLocation()
                }
            }) { [weak self] in
                guard let self else { return }
                let current = self.liveGroups.contains(message.id)
                self.insertionAnchor = nil
                _ = self.follow.expandedDrawer(isCurrent: current)
                // Follow after the expanded row has its new height, not once at
                // the collapsed height and again after measurement.
            })
        }
        cell.host.rootView = AnyView(content
            .transaction { $0.animation = nil; $0.disablesAnimations = true }
            .id(message.id).environment(\.mica, input.theme)
            .environment(\.markdownImages, input.markdownImages)
            .environment(\.transcriptAttachments, attachments)
            .environment(\.transcriptImages, images)
            .environment(\.transcriptImageActions, TranscriptImageActions(
                open: { [workspace = input.workspace, pane = input.pane, images, videos] gallery, index in
                    guard !gallery.isEmpty else { return }
                    workspace.openImages(ImageGallery(images: gallery, index: index, loader: images, videos: videos), beside: pane)
                },
                fail: { [workspace = input.workspace] message in
                    workspace.feedback?.show(title: message, tone: .error, persistent: true)
                }))
            .environment(\.openMermaidDiagram, { [workspace = input.workspace, pane = input.pane] source in
                workspace.openDiagram(source, beside: pane)
            })
            .environment(\.diagramAnnotations, DiagramAnnotationContext(draft: input.workspace.diagramAnnotations))
            .environment(\.textComments, input.workspace.textComments)
            .environment(\.textCommentPane, input.pane)
            .environment(\.paneVisibility, PaneVisibility(workspace: input.workspace, pane: input.pane))
            // A fenced card keeps its Wrap choice as its row is rebuilt.
            .environment(\.fenceWrap, FenceWrapScope(state: input.presentation.fenceWraps, id: message.id))
            .environment(\.transcriptSessionLink, sessionLink)
            .environment(\.transcriptToolContext, toolContext)
            .environment(\.openURL, .reopeningTextComments(.transcript(input.workspace, beside: input.pane, sessionLink: sessionLink),
                                                             theme: input.theme))
            .foregroundStyle(input.theme.text)
            .environment(\.colorScheme, input.theme.dark ? .dark : .light)
            .frame(width: TranscriptLayout.rowWidth(pane: scroll.frame.width, fullWidth: input.fullWidth),
                   alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, TranscriptLayout.gutter).padding(.top, message.id == Self.headerID ? 32 : 12).padding(.bottom, 12)
            .onGeometryChange(for: Measurement.self) {
                Measurement(height: $0.size.height, configuration: token)
            } action: { [weak self, weak cell] measurement in
                guard let self, let cell else { return }
                self.enqueue(measurement.height, id: message.id, cell: cell,
                             configuration: token, generation: generation)
            })
    }

    private struct Measurement: Equatable {
        let height: CGFloat
        let configuration: UUID
    }

    private struct PendingMeasurement {
        weak var cell: NativeTranscriptCell?
        let height: CGFloat
        let configuration: UUID
        let generation: Int
    }

    private func enqueue(_ height: CGFloat, id: String, cell: NativeTranscriptCell,
                         configuration: UUID, generation: Int) {
        guard !stopped, height.isFinite, height > 0 else { return }
        pendingMeasurements[id] = PendingMeasurement(cell: cell, height: ceil(height),
            configuration: configuration, generation: generation)
        guard !measurementFlushQueued else { return }
        measurementFlushQueued = true
        DispatchQueue.main.async { [weak self] in self?.flushMeasurements() }
    }

    private func flushMeasurements() {
        measurementFlushQueued = false
        let pending = pendingMeasurements
        pendingMeasurements.removeAll()
        guard !stopped else { return }
        // The first measured rows are the transcript's first real content.
        defer { if !messages.isEmpty { LaunchMetrics.mark(.contentReady) } }
        let saved = insertionAnchor ?? anchor()
        var changed = IndexSet()
        for (id, value) in pending {
            guard value.generation == widthGeneration,
                  value.cell?.configuration == value.configuration,
                  let row = indices[id], abs((heights[id] ?? 90) - value.height) > 0.5 else { continue }
            heights[id] = value.height
            input.measuredRow?(id, value.height, messages[row].role == "assistant")
            heightOrder.removeAll { $0 == id }
            heightOrder.append(id)
            changed.insert(row)
        }
        while heightOrder.count > 256 {
            let expired = heightOrder.removeFirst()
            heights.removeValue(forKey: expired)
            sections.removeValue(forKey: expired)
        }
        guard !changed.isEmpty else { return }
        // Resize all changed rows and correct the viewport in one nonanimated
        // layout transaction. Expanded content stays clipped until this commits.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            table.noteHeightOfRows(withIndexesChanged: changed)
            table.layoutSubtreeIfNeeded()
            if let id = arrival, let row = indices[id], changed.contains(row) {
                arrival = nil
                awaitingDraftCompletionHeight = false
                if follow.followsBottom, handledDraftOverflowID != id,
                   table.rect(ofRow: row).height > scroll.contentSize.height {
                    startReading(id)
                }
            }
            startReadingOverflowingDraft()
            if follow.followsBottom { positionAtBottom() }
            else if let target = insertionAnchor ?? saved { restore(target) }
        }
        CATransaction.commit()
        publishVisibility()
    }

    /// The first measured overflow starts reading at the reply's beginning.
    /// Do not claim it again if the reader has chosen Latest or scrolled.
    private func startReadingOverflowingDraft() {
        guard let draft = messages.last, draft.role == "assistant-draft", handledDraftOverflowID != draft.id,
              let height = heights[draft.id], scroll.contentSize.height > 0,
              height > scroll.contentSize.height else { return }
        handledDraftOverflowID = draft.id
        if follow.followsBottom { startReading(draft.id) }
    }

    private func startReading(_ id: String) {
        follow.userScrolled(distanceFromBottom: 9)
        insertionAnchor = Anchor(id: id, inset: 0)
    }

    struct Anchor {
        let id: String
        let inset: CGFloat
    }
    func anchor() -> Anchor? {
        let visible = table.row(at: NSPoint(x: 1, y: scroll.contentView.bounds.minY + 1))
        // The loading header is not reading content. Keep the first message's
        // negative inset when it sits below that header at the absolute top.
        let index = messages.first?.id == Self.headerID && messages.count > 1 ? max(1, visible) : visible
        guard messages.indices.contains(index) else { return nil }
        return Anchor(id: messages[index].id, inset: scroll.contentView.bounds.minY - table.rect(ofRow: index).minY)
    }
    func restore(_ anchor: Anchor) {
        guard let index = indices[anchor.id] else { return }
        table.layoutSubtreeIfNeeded()
        scrollToOffset(table.rect(ofRow: index).minY + anchor.inset)
    }
    func invalidateHeights() {
        let saved = insertionAnchor ?? anchor()
        scroll.layoutSubtreeIfNeeded()
        widthGeneration += 1
        heights.removeAll()
        heightOrder.removeAll()
        table.frame.size.width = scroll.contentSize.width
        table.tableColumns[0].width = scroll.contentSize.width
        let visible = table.rows(in: scroll.contentView.bounds)
        if visible.location != NSNotFound {
            for row in visible.location..<min(messages.count, NSMaxRange(visible)) {
                if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NativeTranscriptCell {
                    configure(cell, row: row)
                }
            }
        }
        if follow.followsBottom { positionAtBottom() }
        else if let saved { restore(saved) }
        publishVisibility()
    }
    var distanceFromBottom: CGFloat {
        max(0, table.bounds.height - scroll.contentView.bounds.maxY)
    }

    private func positionAtBottom() {
        guard !messages.isEmpty else { return }
        table.layoutSubtreeIfNeeded()
        scrollToOffset(max(0, table.bounds.height - scroll.contentSize.height))
    }
    private func scrollToOffset(_ offset: CGFloat) {
        let target = min(max(0, offset), max(0, table.bounds.height - scroll.contentSize.height))
        guard abs(scroll.contentView.bounds.minY - target) > 0.5 else { return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private static let headerID = "native-transcript-header"

    /// The table row for a message: the same content under a row identity.
    static func row(from message: TranscriptMessage) -> TranscriptMessage {
        var row = message
        row.id = "message:" + message.id
        return row
    }

    private var header: some View {
        VStack(spacing: 24) {
            if input.hasHistory || input.historyError != nil {
                HStack {
                    if input.historyLoading {
                        KitSpinner()
                        Text("Loading earlier messages…")
                    } else if let error = input.historyError {
                        Text(error).textSelection(.enabled)
                        Button("Retry", action: input.loadHistory).buttonStyle(MicaButtonStyle(compact: true))
                    } else {
                        Button("Load earlier messages", action: input.loadHistory).buttonStyle(MicaButtonStyle(compact: true))
                    }
                }.font(.kit(size: 12)).foregroundStyle(input.theme.muted)
            }
        }
    }

    func receive(_ next: NativeTranscript) {
        guard !stopped else { return }
        updating = true
        defer { updating = false }
        // Copy the environment while it is installed, before anything reads it.
        let previousSessionLink = sessionLink
        let previousToolContext = toolContext
        sessionLink = next.sessionLink
        toolContext = next.toolContext
        linkHover.linkActions = Self.linkActions(next, sessionLink: sessionLink)
        let saved = insertionAnchor ?? anchor()
        let old = messages
        var presented = next.messages
        if let id = next.draftID {
            if next.draft?.finishing == true, presented.last?.id == id, presented.last?.role == "assistant" {
                presented.removeLast()
            }
            if !presented.contains(where: { $0.id == id }) {
                PacedAssistantDraft.traceRow()
                presented.append(TranscriptMessage(id: id, role: "assistant-draft", text: "", tools: []))
            }
        }
        // Only a newly delivered response during a live turn initiates reading.
        // Snapshot/history loads retain the existing restoration behavior.
        if old.contains(where: { $0.id != Self.headerID }), input.active || next.active || old.last?.role == "assistant-draft", follow.followsBottom,
           let last = presented.last, last.role == "assistant", !last.text.isEmpty {
            let id = "message:" + last.id
            if let row = indices[id] {
                if old[row].role == "assistant-draft" {
                    arrival = id
                    awaitingDraftCompletionHeight = true
                }
            } else {
                arrival = id
                awaitingDraftCompletionHeight = false
            }
        }
        let styleChanged = input.theme != next.theme || typography != next.typography
            || input.fullWidth != next.fullWidth
            || previousSessionLink?.serverID != sessionLink?.serverID || previousToolContext != toolContext
            || input.presentation !== next.presentation || input.workspace !== next.workspace
            || input.attachmentSession != next.attachmentSession || input.attachmentClient?.serverID != next.attachmentClient?.serverID
        let resume = next.resumeRequest != input.resumeRequest
        if input.attachmentSession != next.attachmentSession || input.attachmentClient?.serverID != next.attachmentClient?.serverID {
            attachments = next.attachmentClient.map { TranscriptAttachmentStore(client: $0, session: next.attachmentSession) }
        }
        let turnFinished = input.active && !next.active
        if input.workspace !== next.workspace { input.workspace.textComments.unregister(self) }
        next.workspace.textComments.register(self)
        let oldLiveGroups = liveGroups
        liveGroups = Set(ToolGroupActivity.liveGroups(in: next.messages, active: next.active).map { "message:" + $0 })
        let activityChanged = oldLiveGroups.symmetricDifference(liveGroups)
        input = next
        typography = next.typography
        scroll.backgroundColor = NSColor(next.theme.surface)
        scroll.useKitScrollers(next.theme)
        table.backgroundColor = NSColor(next.theme.surface)
        linkHover.color = NSColor(next.theme.accent)
        let header = TranscriptMessage(id: Self.headerID, role: "header",
            text: "\(next.hasHistory)|\(next.historyLoading)|\(next.historyError ?? "")", tools: [])
        // Namespace message identities separately from container-owned rows.
        let headers = next.hasHistory || next.historyError != nil ? [header] : []
        let base = rebuildRows(from: presented, headers: headers)
        source = presented
        // Rows before `base` are unchanged in identity, position, and value.
        let diff = messages[base...].map(\.id).difference(from: old[min(base, old.count)...].map(\.id))
        var removals = IndexSet(), insertions = IndexSet()
        var removedIDs = Set<String>()
        for change in diff {
            switch change {
            case .remove(let offset, let id, _): removals.insert(base + offset); removedIDs.insert(id)
            case .insert(let offset, _, _): insertions.insert(base + offset)
            }
        }
        // Measurements of rows that left the transcript are not reused.
        let gone = removedIDs.filter { indices[$0] == nil }
        if !gone.isEmpty {
            for id in gone { heights.removeValue(forKey: id) }
            heightOrder.removeAll { gone.contains($0) }
        }
        if old.isEmpty { table.reloadData() }
        else if !diff.isEmpty {
            // Keep this content anchor through asynchronous measurements of the
            // inserted page, including the row just above the old first message.
            if !follow.followsBottom { insertionAnchor = saved }
            table.beginUpdates()
            table.removeRows(at: removals, withAnimation: [])
            table.insertRows(at: insertions, withAnimation: [])
            table.endUpdates()
        }
        let previous = Dictionary(uniqueKeysWithValues: old[min(base, old.count)...].map { ($0.id, $0) })
        var reconfigure = IndexSet(integersIn: (styleChanged ? 0 : base)..<messages.count)
        for id in activityChanged { if let row = indices[id] { reconfigure.insert(row) } }
        for row in reconfigure {
            let message = messages[row]
            guard row < base || previous[message.id] != message || styleChanged || activityChanged.contains(message.id) else { continue }
            heights.removeValue(forKey: message.id)
            heightOrder.removeAll { $0 == message.id }
            if !insertions.contains(row), let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NativeTranscriptCell {
                configure(cell, row: row)
            }
        }
        sections = sections.filter { indices[$0.key] != nil }
        if resume {
            arrival = nil
            awaitingDraftCompletionHeight = false
            insertionAnchor = nil
            if let draft = messages.last, draft.role == "assistant-draft" {
                handledDraftOverflowID = draft.id
            }
            follow.resume()
        }
        if styleChanged { invalidateHeights() }
        if follow.followsBottom && !awaitingDraftCompletionHeight { positionAtBottom() }
        else if !diff.isEmpty, let saved { restore(saved) }
        publishVisibility()
        updateHistoryRelease(turnFinished: turnFinished)
        if messages.isEmpty { LaunchMetrics.mark(.contentReady) }
        // Rows reconfigured under the pointer may no longer show its link.
        if linkHover.hovered != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.stopped else { return }
                self.linkHover.refresh()
            }
        }
    }

    /// Loaded history is released once the reader has stayed at the live
    /// bottom for the release delay, or when a turn finishes while they are there.
    private func updateHistoryRelease(turnFinished: Bool = false) {
        guard !stopped, follow.followsBottom, input.hasLoadedHistory, !input.historyLoading else {
            historyRelease?.cancel(); historyRelease = nil
            return
        }
        if turnFinished { historyRelease?.cancel(); historyRelease = nil }
        guard historyRelease == nil else { return }
        let delay = turnFinished ? Duration.zero : input.historyReleaseDelay
        // Released asynchronously: the transcript must not mutate session
        // state while SwiftUI is updating this view.
        historyRelease = Task { @MainActor [weak self] in
            if delay > .zero { do { try await Task.sleep(for: delay) } catch { return } }
            guard !Task.isCancelled, let self, !self.stopped, self.follow.followsBottom,
                  self.input.hasLoadedHistory, !self.input.historyLoading else { return }
            self.historyRelease = nil
            self.input.releaseHistory()
        }
    }

    /// Replaces `messages` and `indices` for `next`, reusing rows for its
    /// unchanged leading messages. Returns how many leading rows are unchanged
    /// in identity, position, and value.
    private func rebuildRows(from next: [TranscriptMessage], headers: [TranscriptMessage], reuse: Bool = true) -> Int {
        let oldHeaders = messages.first?.id == Self.headerID ? 1 : 0
        // Rows map one-to-one onto source messages only when the previous
        // update had no duplicate identities.
        let reusable = reuse && oldHeaders == headers.count && messages.prefix(oldHeaders).elementsEqual(headers)
            && messages.count == headers.count + source.count
        var stable = 0
        if reusable {
            let limit = min(source.count, next.count)
            while stable < limit, source[stable] == next[stable] { stable += 1 }
        }
        let retained = reusable ? headers.count + stable : 0
        var rows: [TranscriptMessage]
        if reusable {
            rows = Array(messages.prefix(retained))
            for row in messages[retained...] { indices.removeValue(forKey: row.id) }
        } else {
            rows = headers
            indices = [:]
            for (index, row) in headers.enumerated() { indices[row.id] = index }
        }
        // Replayed/overlapping updates must not give the native table duplicate
        // identities. Keep the first position and the latest value for each ID.
        // Normalize the rows themselves, not just the lookup used by anchors.
        for message in next[stable...] {
            let row = Self.row(from: message)
            if let index = indices[row.id] {
                // A duplicate of a retained row changes that row's value.
                guard index >= retained else { return rebuildRows(from: next, headers: headers, reuse: false) }
                rows[index] = row
            } else {
                indices[row.id] = rows.count
                rows.append(row)
            }
        }
        messages = rows
        return retained
    }

    private func viewportChanged() {
        guard !stopped, !updating else { return }
        let newWidth = scroll.contentSize.width
        let newPane = scroll.frame.width
        let newHeight = scroll.contentSize.height
        if abs(newWidth - width) > 0.5 || abs(newPane - paneWidth) > 0.5 {
            let rows = TranscriptLayout.rowWidth(pane: newPane, fullWidth: input.fullWidth)
            let measured = TranscriptLayout.rowWidth(pane: paneWidth, fullWidth: input.fullWidth)
            width = newWidth
            paneWidth = newPane
            if rows != measured {
                invalidateHeights()
            } else {
                // The reading column keeps its width, so rows keep their
                // heights and only recentre, as when a sidebar is dragged
                // or a legacy scroller comes or goes.
                table.frame.size.width = newWidth
                table.tableColumns[0].width = newWidth
            }
        }
        if newHeight != viewport {
            viewport = newHeight
            startReadingOverflowingDraft()
            if follow.followsBottom && !awaitingDraftCompletionHeight { positionAtBottom() }
            else if let insertionAnchor { restore(insertionAnchor) }
        }
        publishVisibility()
    }

    private func userScrolled() {
        guard !stopped else { return }
        insertionAnchor = nil
        arrival = nil
        awaitingDraftCompletionHeight = false
        follow.userScrolled(distanceFromBottom: distanceFromBottom)
        publishVisibility()
        if scroll.contentView.bounds.minY < 240, !follow.followsBottom,
           input.hasHistory, !input.historyLoading, input.historyError == nil {
            input.loadHistory()
        }
        updateHistoryRelease()
    }

    private func publishVisibility() {
        guard !stopped else { return }
        publishReadingLocation()
        let outOfView: Bool
        if messages.isEmpty { outOfView = false }
        else {
            let frame = table.rect(ofRow: messages.count - 1)
            let viewport = scroll.contentView.bounds
            outOfView = frame.maxY <= viewport.minY || frame.minY >= viewport.maxY
                || (messages.last.map { $0.role == "assistant" || $0.role == "assistant-draft" } == true
                    && frame.height > viewport.height && distanceFromBottom > 8)
        }
        guard outOfView != lastOutOfView else { return }
        lastOutOfView = outOfView
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.input.latestOutOfView = self.lastOutOfView
        }
    }

    private func publishReadingLocation() {
        guard let reading = input.reading else { return }
        let bounds = scroll.contentView.bounds
        let visible = table.rows(in: bounds)
        var location: TranscriptReadingState.Location?
        if visible.location != NSNotFound {
            for row in visible.location..<min(messages.count, NSMaxRange(visible)) {
                let message = messages[row]
                let frame = table.rect(ofRow: row)
                guard message.role == "assistant", frame.height > bounds.height,
                      let values = sections[message.id], !values.isEmpty else { continue }
                let offset = (distanceFromBottom <= 8 ? bounds.maxY : bounds.minY) - frame.minY - 12
                let selected = values.lastIndex(where: { $0.offset <= offset + 24 }) ?? 0
                location = .init(message: message.id, sections: values, selected: selected)
                break
            }
        }
        let current = location
        DispatchQueue.main.async { [weak self, weak reading] in
            guard let self, !self.stopped, let reading else { return }
            if reading.location != current { reading.location = current }
            reading.navigate = { [weak self] section in self?.navigate(to: section) }
        }
    }

    private func navigate(to section: Int) {
        guard let location = input.reading?.location,
              let target = location.sections.first(where: { $0.id == section }) else { return }
        arrival = nil
        awaitingDraftCompletionHeight = false
        follow.userScrolled(distanceFromBottom: 9)
        let destination = Anchor(id: location.message, inset: target.offset + 12)
        insertionAnchor = destination
        restore(destination)
        publishVisibility()
    }

    func stop() {
        stopped = true
        input.workspace.textComments.unregister(self)
        historyRelease?.cancel(); historyRelease = nil
        pendingMeasurements.removeAll()
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        scrollObserver = nil
        scroll.stopWheelRouting()
        linkHover.detach()
        scroll.changed = nil
        scroll.userScrolled = nil
        scroll.willScroll = nil
        table.delegate = nil
        table.dataSource = nil
        scroll.documentView = nil
    }
}

extension NativeTranscriptCoordinator: TextCommentRevealer {
    /// The row showing scope's words, and how to open the tool output
    /// holding them.
    private func commentRow(_ scope: String) -> (id: String, open: () -> Void)? {
        if indices[scope] != nil { return (scope, {}) }
        if scope.hasPrefix("tool:") {
            let tool = String(scope.dropFirst("tool:".count))
            guard let message = messages.first(where: { $0.role == "tools" && $0.tools.contains { $0.id == tool } })
            else { return nil }
            let drawer = input.presentation.drawer(for: String(message.id.dropFirst("message:".count)))
            let live = liveGroups.contains(message.id)
            return (message.id, {
                if case .group(false) = drawer.disclosure(count: message.tools.count, live: live) { drawer.expanded = true }
                drawer.selectedTool = tool
            })
        }
        if scope.hasPrefix("shell:") {
            let run = String(scope.dropFirst("shell:".count))
            return messages.first { $0.bash?.id == run }.map { ($0.id, {}) }
        }
        return nil
    }

    func showsTextComments(in scope: String, pane: WorkspacePane?) -> Bool {
        !stopped && (pane ?? input.pane) == input.pane && commentRow(scope) != nil
    }

    /// Opens the tool output holding the words, scrolls them to the middle
    /// of the transcript, and keeps them there as rows are measured.
    func revealTextComment(_ mark: TextCommentMark, in scope: String,
                           while current: () -> Bool) async -> TextCommentPlace? {
        guard current(), let target = commentRow(scope) else { return nil }
        target.open()
        arrival = nil
        awaitingDraftCompletionHeight = false
        follow.userScrolled(distanceFromBottom: 9)
        // The row is built once it's in view; then its words can be found.
        if let row = indices[target.id] {
            table.layoutSubtreeIfNeeded()
            let frame = table.rect(ofRow: row)
            let top = frame.height > scroll.contentSize.height ? frame.minY : frame.midY - scroll.contentSize.height / 2
            insertionAnchor = Anchor(id: target.id, inset: top - frame.minY)
            scrollToOffset(top)
        }
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(50))
            guard current(), !stopped, let row = indices[target.id], let window = scroll.window else { return nil }
            table.layoutSubtreeIfNeeded()
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NativeTranscriptCell,
                  let (field, rect) = TextCommentMarkFinder.find(mark, in: cell) else { continue }
            TextCommentMarkFinder.scrollInner(rect, of: field, outside: scroll)
            let words = table.convert(rect, from: field)
            let rowTop = table.rect(ofRow: row).minY
            scrollToOffset(words.midY - scroll.contentSize.height / 2)
            insertionAnchor = Anchor(id: target.id, inset: scroll.contentView.bounds.minY - rowTop)
            publishVisibility()
            scroll.layoutSubtreeIfNeeded()
            return TextCommentPlace(rect: window.convertToScreen(field.convert(rect, to: nil)), window: window)
        }
        return nil
    }
}

@MainActor final class NativeTranscriptCell: NSTableCellView {
    var configuration = UUID()
    let host = NSHostingView(rootView: AnyView(EmptyView()))
    private var trailing: NSLayoutConstraint?
    /// How far the row's content reaches past the cell's trailing edge,
    /// under a legacy scroller. The part there is gutter and stays masked.
    var overhang: CGFloat = 0 {
        didSet { if overhang != oldValue { trailing?.constant = overhang } }
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        host.translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = [.intrinsicContentSize]
        addSubview(host)
        let trailing = host.trailingAnchor.constraint(equalTo: trailingAnchor)
        self.trailing = trailing
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            trailing,
            host.topAnchor.constraint(equalTo: topAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}


/// Only input-driven scrolling changes the follow policy; layout scrolls do not.
@MainActor final class NativeTranscriptScrollView: NSScrollView {
    var changed: (() -> Void)?
    /// Called as the scroller and content view are placed, before their
    /// contents lay out.
    var retiled: (() -> Void)?
    var userScrolled: (() -> Void)?
    var willScroll: ((NSEvent) -> Void)?
    private var queued = false
    private var wheelMonitor: Any?

    func startWheelRouting() {
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
                  self.contentView.bounds.contains(self.contentView.convert(event.locationInWindow, from: nil)),
                  let hit = self.contentView.hitTest(self.convert(event.locationInWindow, from: nil)) else { return event }
            let target = self.verticalRecipient(from: hit, delta: event.scrollingDeltaY)
            // Native child scrollers consume wheel events even at their boundary.
            // Chain to the nearest ancestor that can scroll in this direction.
            let nearest = (hit as? NSScrollView) ?? hit.enclosingScrollView
            if target !== nearest {
                target.scrollWheel(with: event)
                return nil
            }
            return event
        }
    }

    func verticalRecipient(from hit: NSView, delta: CGFloat) -> NSScrollView {
        var view: NSView? = hit
        while let current = view, current !== self {
            if let candidate = current as? NSScrollView, candidate !== self,
               let document = candidate.documentView {
                let maximum = max(0, document.bounds.height - candidate.contentSize.height)
                let origin = candidate.contentView.bounds.minY - document.bounds.minY
                let fromTop = document.isFlipped ? origin : maximum - origin
                if maximum > 1, (delta > 0 && fromTop > 0.5) || (delta < 0 && fromTop < maximum - 0.5) {
                    return candidate
                }
            }
            view = current.superview
        }
        return self
    }

    func stopWheelRouting() {
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        wheelMonitor = nil
    }

    override func layout() {
        super.layout()
        queueChanged()
    }
    /// A scroller style change, as when a mouse is connected, re-tiles the
    /// view without laying it out.
    override func tile() {
        super.tile()
        retiled?()
        queueChanged()
    }
    private func queueChanged() {
        guard !queued else { return }
        queued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queued = false
            self.changed?()
        }
    }
    override func scrollWheel(with event: NSEvent) {
        willScroll?(event)
        super.scrollWheel(with: event)
        userScrolled?()
    }
}
private struct NativeMessageRow: View {
    let message: TranscriptMessage
    let presentation: TranscriptPresentationState
    let workspace: WorkspaceState
    let inProgress: Bool
    let onSections: ([TranscriptReadingSection]) -> Void
    let onExpand: () -> Void
    @Environment(\.mica) private var theme
    @Environment(\.textCommentPane) private var pane
    var body: some View {
        if let bash = message.bash {
            BashExecutionView(execution: bash)
        } else if let origin = message.plugin {
            PluginMessageRow(message: message, origin: origin,
                             state: presentation.drawer(for: "plugin:" + origin.turnID), onExpand: onExpand)
        } else if let marker = message.marker {
            TranscriptMarkerRow(marker: marker, state: presentation.drawer(for: String(message.id.dropFirst("message:".count))),
                                onExpand: onExpand)
        } else if let inbox = message.inbox {
            SubagentInboxRow(message: inbox)
        } else if let peer = message.peer {
            PeerMessageRow(message: peer)
        } else if let sent = message.agentMessage {
            PeerMessageRow(message: sent)
        } else if let task = message.task {
            TaskResultRow(id: message.id, task: task)
        } else if message.role == "tools" {
            VStack(alignment: .leading, spacing: 12) {
                ToolActivityView(tools: message.tools, workspace: workspace,
                                 state: presentation.drawer(for: String(message.id.dropFirst("message:".count))), inProgress: inProgress, onExpand: onExpand)
                // The images the run's show_image calls presented, as one gallery.
                TranscriptGallery(images: TranscriptGalleries.shownImages(message.tools))
            }
        } else {
                                VStack(alignment: .leading, spacing: 12) {
                                    if message.role == "preview" {
                                        Text("Preview").font(.kit(size: 12, weight: .semibold))
                                    }
                                    let comments = message.role == "user" ? TextAnnotationText.split(message.text)
                                        : (text: message.text, annotations: [TextAnnotationText.Sent]())
                                    let parts = message.role == "user" ? BrowserAnnotationText.split(comments.text)
                                        : (text: comments.text, annotations: [BrowserAnnotationText.Sent]())
                                    let diagramParts = message.role == "user" ? DiagramAnnotationText.split(parts.text)
                                        : (text: parts.text, annotations: [DiagramAnnotationText.Sent]())
                                    if !diagramParts.text.isEmpty { MarkdownView(source: diagramParts.text, onSections: message.role == "assistant" ? onSections : nil) }
                                    TranscriptAnnotations(annotations: message.annotations ?? [])
                                    TranscriptBrowserAnnotations(annotations: parts.annotations,
                                                                 state: presentation.drawer(for: TranscriptPresentationState.browserAnnotationsKey(message.id)),
                                                                 onExpand: onExpand)
                                    TranscriptDiagramAnnotations(annotations: diagramParts.annotations,
                                                                 state: presentation.drawer(for: TranscriptPresentationState.diagramAnnotationsKey(message.id)),
                                                                 onExpand: onExpand)
                                    TranscriptTextComments(comments: comments.annotations,
                                                           state: presentation.drawer(for: TranscriptPresentationState.textCommentsKey(message.id)),
                                                           onExpand: onExpand)
                                    TranscriptAttachments(attachments: message.attachments ?? [])
                                }
                                .environment(\.textCommentMarks, workspace.textComments.marks(in: message.id))
                                .padding(.horizontal, message.role == "user" ? 20 : 0)
                                .padding(.vertical, message.role == "user" ? 18 : 0)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background {
                                    if message.role == "user" {
                                        RoundedRectangle(cornerRadius: 4).fill(theme.raised)
                                        RoundedRectangle(cornerRadius: 4).fill(theme.accent.opacity(theme.dark ? 0.18 : 0.12))
                                    }
                                }
                                .padding(.vertical, message.role == "user" ? 6 : 0)
                                .background(MessageCopyRegion(markdown: message.text))
                                .background(CommentSourceRegion(source: .init(
                                    label: message.role == "user" ? "Your message" : "Assistant reply", scope: message.id,
                                    pane: pane)))
        }
    }
}
