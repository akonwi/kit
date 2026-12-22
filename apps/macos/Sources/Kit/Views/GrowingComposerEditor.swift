import AppKit
import KitHighlighting
import KitPresentation
import KitTranscript
import SwiftUI
import UniformTypeIdentifiers

/// Grows with the draft up to a bounded height, then scrolls within the composer.
struct GrowingComposerEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var focusRequest: Int
    var focusAtEndRequest: Int? = nil
    var foreground: Color
    var placeholderColor: Color
    var attachmentDrop: ([NSItemProvider]) -> Bool
    var attachmentDropTargeted: (Bool) -> Void
    var submit: () -> Void
    var shellEnabled = true
    var placeholder = "Ask Kit..."
    var focusEnabled = true
    var accessibilityLabel = "Message composer"
    var exitShell: (() -> Void)? = nil
    var cancel: (() -> Void)? = nil
    var openPalette: (() -> Void)? = nil
    var focusDock: (() -> Void)? = nil
    var mentions: ComposerMentionState? = nil
    var history: ComposerHistoryState? = nil
    var historySession = ""
    var historyClient: (any ComposerHistoryClient)? = nil
    var recallQueued: (() -> Bool)? = nil
    var mentionRevision = 0
    var mentionIdentity = ""
    var mentionLoader: (@Sendable (Bool) async throws -> FileIndex)? = nil
    /// Lists the sessions a `#` mention can reference.
    var sessionMentionLoader: (@Sendable () async throws -> [SessionMention])? = nil
    var pickerAnchor: ComposerPickerAnchor? = nil
    var theme = MicaTheme(dark: false)
    /// Where the caret was, kept outside the view so a remounted editor puts
    /// it back. Without a saved range the caret starts at the end of the text.
    var selection: Binding<NSRange?>? = nil
    /// The tallest the editor grows before it scrolls.
    var maximumHeight = ComposerScrollView.maximumHeight
    /// Up and Down, for a field that steps through something with them;
    /// returns whether it took the key. Others move the caret.
    var arrow: ((_ up: Bool) -> Bool)? = nil
    /// Whether `focused` follows the editor being first responder, rather
    /// than its being edited, as a comment box's border does.
    var focusFollowsResponder = false

    func makeNSView(context: Context) -> ComposerScrollView {
        let scroll = ComposerScrollView()
        let view = scroll.editor
        view.delegate = context.coordinator
        view.registerForDraggedTypes([.fileURL, .png, .tiff])
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.drawsBackground = false
        view.font = Typography.shared.font(size: 14)
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.setAccessibilityLabel(accessibilityLabel)
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        return scroll
    }

    func updateNSView(_ scroll: ComposerScrollView, context: Context) {
        let view = scroll.editor
        context.coordinator.parent = self
        scroll.useKitScrollers(theme)
        scroll.maximumHeight = maximumHeight
        view.arrow = arrow
        view.responderChanged = focusFollowsResponder ? { [weak coordinator = context.coordinator] focused in
            guard let coordinator, coordinator.parent.focused != focused else { return }
            coordinator.parent.focused = focused
        } : nil
        view.pickerAnchor = pickerAnchor
        pickerAnchor?.changed = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }; coordinator?.renderMentions(view)
        }
        view.submit = submit
        view.openPalette = openPalette
        view.focusDock = focusDock
        view.exitShell = exitShell
        view.cancel = cancel
        view.shellEnabled = shellEnabled
        view.mentions = mentions
        view.history = history
        view.historySession = historySession
        view.historyClient = historyClient
        view.recallQueued = recallQueued
        view.mentionOpened = { [weak coordinator = context.coordinator] in coordinator?.loadMentions() }
        view.mentionChanged = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }; coordinator?.renderMentions(view)
        }
        if context.coordinator.identity != mentionIdentity {
            context.coordinator.identity = mentionIdentity
            mentions?.reset(); history?.reset(identity: mentionIdentity)
        }
        view.attachmentDrop = attachmentDrop
        view.attachmentDropTargeted = attachmentDropTargeted
        view.isEditable = context.environment.isEnabled
        view.isSelectable = context.environment.isEnabled
        if view.draftText != text {
            view.setDraftText(text)
            scroll.revealSelectionAfterLayout = true
            mentions?.close(); history?.close()
        }
        context.coordinator.previousText = view.string
        if !context.coordinator.selectionRestored {
            context.coordinator.selectionRestored = true
            let length = view.string.utf16.count
            let saved = selection?.wrappedValue ?? NSRange(location: length, length: 0)
            let location = min(saved.location, length)
            view.setSelectedRange(NSRange(location: location, length: min(saved.length, length - location)))
            scroll.revealSelectionAfterLayout = true
        }
        view.font = Typography.shared.font(size: 14, mono: !view.shellPrefix.isEmpty)
        view.textColor = NSColor(foreground)
        view.typingAttributes = [.font: view.font!, .foregroundColor: NSColor(foreground)]
        view.placeholder = view.shellPrefix.isEmpty ? placeholder : "Shell command…"
        context.coordinator.highlight(view)
        view.insertionPointColor = NSColor(foreground)
        view.placeholderColor = NSColor(placeholderColor)
        view.needsDisplay = true
        view.invalidateIntrinsicContentSize()
        scroll.invalidateIntrinsicContentSize()
        scroll.needsLayout = true
        context.coordinator.renderMentions(view)
        if focusEnabled && context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            if focusAtEndRequest == focusRequest {
                view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
                scroll.revealSelectionAfterLayout = true
            }
            view.requestFocusWhenAttached()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ComposerScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return CGSize(width: width, height: min(maximumHeight, nsView.contentHeight(width: width)))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    static func dismantleNSView(_ scroll: ComposerScrollView, coordinator: Coordinator) {
        let view = scroll.editor
        coordinator.highlightTask?.cancel()
        coordinator.panel.dismiss(); coordinator.parent.mentions?.close()
        coordinator.historyPanel.dismiss(); coordinator.parent.history?.close()
        view.mentionChanged = nil; view.mentionOpened = nil; view.openPalette = nil
        // The editor's edit history ends with it.
        view.undoManager?.removeAllActions()
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GrowingComposerEditor
        let panel = ComposerMentionPanel()
        let historyPanel = ComposerMentionPanel()
        var highlightTask: Task<Void, Never>?
        var highlightedSource: String?
        var highlightedTheme: MicaTheme?
        var previousText: String
        var identity: String
        var lastFocusRequest: Int?
        /// Set once the first update has placed the caret; selection changes
        /// before then come from loading the draft, not from the user.
        var selectionRestored = false
        init(_ parent: GrowingComposerEditor) {
            self.parent = parent
            lastFocusRequest = parent.focusAtEndRequest == parent.focusRequest ? nil : parent.focusRequest
            previousText = parent.text; identity = parent.mentionIdentity
        }
        deinit { highlightTask?.cancel() }
        func highlight(_ view: ComposerTextView) {
            guard !view.hasMarkedText() else { return }
            let source = view.string, theme = parent.theme
            guard !view.shellPrefix.isEmpty else {
                highlightTask?.cancel(); highlightedSource = nil; highlightedTheme = nil
                view.highlightSessionMentions(theme: theme)
                return
            }
            guard highlightedSource != source || highlightedTheme != theme else { return }
            highlightedSource = source; highlightedTheme = theme
            highlightTask?.cancel()
            view.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: source.utf16.count))
            view.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: source.utf16.count))
            highlightTask = Task { [weak view] in
                do {
                    try await Task.sleep(for: .milliseconds(40))
                    let spans = try await CodeSyntaxHighlighter.shared.spans(for: .init(source: source, language: "bash"))
                    guard !Task.isCancelled, let view, view.string == source, !view.shellPrefix.isEmpty, !view.hasMarkedText() else { return }
                    view.applyShellHighlighting(spans, theme: theme)
                } catch { /* Plain text stays editable if parsing is unavailable. */ }
            }
        }
        func loadMentions(force: Bool = false) {
            guard let mentions = parent.mentions else { return }
            switch mentions.kind {
            case .file:
                guard let loader = parent.mentionLoader else { return }
                mentions.load(loader, force: force)
            case .session:
                guard let loader = parent.sessionMentionLoader else { return }
                mentions.loadSessions(loader)
            }
        }
        func renderMentions(_ view: ComposerTextView) {
            if let history = parent.history {
                historyPanel.showHistory(editor: view, state: history, theme: parent.theme,
                    select: { [weak view] entry in view?.insertHistory(entry) },
                    retry: { [weak view] in view?.retryHistory() })
            } else { historyPanel.dismiss() }
            guard view.shellPrefix.isEmpty, parent.history?.isOpen != true else {
                if parent.mentions?.isOpen == true { parent.mentions?.close() }
                panel.dismiss(); return
            }

            guard let mentions = parent.mentions else { panel.dismiss(); return }
            panel.show(editor: view, state: mentions, theme: parent.theme, select: { [weak view] key in
                view?.insertMention(key)
            }, retry: { [weak self] in self?.loadMentions(force: true) })
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? ComposerTextView else { return }
            if selectionRestored { parent.selection?.wrappedValue = view.selectedRange() }
            guard view.string == previousText,
                  let mentions = parent.mentions, mentions.isOpen else { return }
            if view.selectedRange().length != 0 || view.selectedRange().location != NSMaxRange(mentions.range) {
                mentions.close(); panel.dismiss()
            }
        }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? ComposerTextView else { return }
            let draft = view.draftText
            if !view.hasMarkedText() { view.setDraftText(draft) }
            if parent.history?.mode == .bash { parent.history?.setQuery(view.string.trimmingCharacters(in: .whitespacesAndNewlines)) }
            // Shell commands take no mentions; `#` there starts a comment.
            let opened = view.shellPrefix.isEmpty &&
                parent.mentions?.observe(previous: previousText, next: view.string, pasted: view.pasting || view.hasMarkedText()) == true
            previousText = view.string
            parent.text = draft
            highlight(view)
            if opened { loadMentions() }
            renderMentions(view)
            view.invalidateIntrinsicContentSize()
            view.enclosingScrollView?.invalidateIntrinsicContentSize()
            (view.enclosingScrollView as? ComposerScrollView)?.revealSelectionAfterLayout = true
            view.enclosingScrollView?.needsLayout = true
            view.needsDisplay = true
        }
        func textDidBeginEditing(_ notification: Notification) { parent.focused = true }
        func textDidEndEditing(_ notification: Notification) { parent.focused = false }
    }
}

/// The document keeps its full height so selection, keyboard navigation, and
/// paste reveal the caret through AppKit's normal text scrolling behavior.
final class ComposerScrollView: NSScrollView {
    static let maximumHeight: CGFloat = 240
    /// The tallest this editor grows before it scrolls.
    var maximumHeight = ComposerScrollView.maximumHeight
    /// The height of one line of the draft, which a recording strip in the editor's place matches.
    @MainActor static var lineHeight: CGFloat {
        ceil(NSLayoutManager().defaultLineHeight(for: Typography.shared.font(size: 14)))
    }
    let editor = ComposerTextView(frame: .zero)
    var revealSelectionAfterLayout = false

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        documentView = editor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func contentHeight(width: CGFloat) -> CGFloat {
        guard let container = editor.textContainer, let layout = editor.layoutManager,
              let font = editor.font else { return 20 }
        container.containerSize = NSSize(width: max(1, width), height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return ceil(max(layout.defaultLineHeight(for: font), layout.usedRect(for: container).maxY,
                        layout.extraLineFragmentRect.maxY))
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: min(maximumHeight, contentHeight(width: contentSize.width)))
    }

    override func layout() {
        super.layout()
        let height = contentHeight(width: contentSize.width)
        let size = NSSize(width: contentSize.width, height: max(contentSize.height, height))
        if editor.frame.size != size { editor.setFrameSize(size) }
        if revealSelectionAfterLayout {
            revealSelectionAfterLayout = false
            editor.scrollRangeToVisible(editor.selectedRange())
        }
    }
}

final class ComposerTextView: NSTextView {
    /// The editor's own edit history, which lives and dies with it.
    ///
    /// AppKit's text undo actions target the text storage without retaining
    /// it. On the window's undo manager they would outlive an editor that
    /// SwiftUI removes, as when a session tab closes or an interaction dock
    /// replaces the composer, and a later Undo would message the freed
    /// storage. Owning the history also keeps Undo in one input from
    /// reaching another input, or the file source an annotation input sits in.
    private let editHistory = UndoManager()
    override var undoManager: UndoManager? { editHistory }

    /// Undo and Redo stop here so they act on this editor's history, not on
    /// the window's or an enclosing editor's.
    @objc func undo(_ sender: Any?) { if allowsUndo { editHistory.undo() } }
    @objc func redo(_ sender: Any?) { if allowsUndo { editHistory.redo() } }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            (item as? NSMenuItem)?.title = editHistory.undoMenuItemTitle
            return allowsUndo && editHistory.canUndo
        case #selector(redo(_:)):
            (item as? NSMenuItem)?.title = editHistory.redoMenuItemTitle
            return allowsUndo && editHistory.canRedo
        default:
            return super.validateUserInterfaceItem(item)
        }
    }
    private var pendingFocus = false
    func requestFocusWhenAttached() {
        pendingFocus = true
        DispatchQueue.main.async { [weak self] in self?.applyPendingFocus() }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, pendingFocus {
            DispatchQueue.main.async { [weak self] in self?.applyPendingFocus() }
        }
    }
    private func applyPendingFocus() {
        guard pendingFocus, let window else { return }
        if window.makeFirstResponder(self) { pendingFocus = false }
    }

    weak var pickerAnchor: ComposerPickerAnchor?
    var placeholderColor = NSColor.placeholderTextColor
    var placeholder = "Ask Kit..."
    var shellEnabled = true
    private(set) var shellPrefix = ""
    var exitShell: (() -> Void)?
    var draftText: String { shellPrefix + string }

    /// Prefixes are transport syntax; the editor contains only the command.
    func setDraftText(_ draft: String) {
        let prefix = shellEnabled ? (draft.hasPrefix("!!") ? "!!" : draft.hasPrefix("!") ? "!" : "") : ""
        let visible = String(draft.dropFirst(prefix.count))
        let oldPrefix = shellPrefix
        let selection = selectedRange()
        shellPrefix = prefix
        if string != visible {
            string = visible
            let removed = max(0, prefix.count - oldPrefix.count)
            let location = min(visible.utf16.count, max(0, selection.location - removed))
            setSelectedRange(NSRange(location: location, length: min(selection.length, visible.utf16.count - location)))
        }
        if oldPrefix != prefix {
            // Prefix removal changes native edit ranges. Begin a fresh undo group
            // for the new editing mode; syntax coloring never changes that group.
            editHistory.removeAllActions()
        }
    }

    /// The tint behind a session mention token, here and in the transcript.
    static func sessionMentionTint(_ theme: MicaTheme) -> NSColor { NSColor(theme.accent.opacity(0.14)) }

    /// Draws each session mention token in accent on a light accent tint.
    /// The text stays the raw token, so it edits like any other text.
    func highlightSessionMentions(theme: MicaTheme) {
        guard let layoutManager else { return }
        let all = NSRange(location: 0, length: string.utf16.count)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
        for match in SessionMentions.matches(in: string) {
            layoutManager.addTemporaryAttributes([.foregroundColor: NSColor(theme.accent),
                                                  .backgroundColor: Self.sessionMentionTint(theme)],
                                                 forCharacterRange: match.range)
        }
    }

    func applyShellHighlighting(_ spans: [SyntaxSpan], theme: MicaTheme) {
        guard let layoutManager else { return }
        let length = string.utf16.count
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: length))
        for span in spans where span.range.location >= 0 && NSMaxRange(span.range) <= length {
            let fallback: Color = switch span.role {
            case "comment": theme.muted
            case "string", "escape": theme.success
            case "keyword", "keywordType", "function", "type", "builtin": theme.accent
            default: theme.text
            }
            layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor(theme.syntax(span.role, fallback: fallback)), forCharacterRange: span.range)
        }
    }
    var attachmentDrop: (([NSItemProvider]) -> Bool)?
    var attachmentDropTargeted: ((Bool) -> Void)?

    var submit: (() -> Void)?
    var openPalette: (() -> Void)?
    var focusDock: (() -> Void)?
    var mentions: ComposerMentionState?
    var history: ComposerHistoryState?
    var historySession = ""
    var historyClient: (any ComposerHistoryClient)?
    var recallQueued: (() -> Bool)?
    var mentionOpened: (() -> Void)?
    var mentionChanged: (() -> Void)?
    var pasting = false

    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        if pasteAttachments(from: .general) { return }
        pasting = true; defer { pasting = false }
        super.paste(sender)
    }

    func pasteAttachments(from pasteboard: NSPasteboard) -> Bool {
        guard isEditable, shellPrefix.isEmpty, let attachmentDrop else { return false }
        let providers = attachmentProviders(from: pasteboard.pasteboardItems ?? [])
        if !providers.isEmpty { return attachmentDrop(providers) }
        guard let text = pasteboard.string(forType: .string),
              let urls = Self.pastedFileURLs(text) else { return false }
        return attachmentDrop(urls.map { NSItemProvider(item: $0 as NSURL, typeIdentifier: UTType.fileURL.identifier) })
    }

    private static func pastedFileURLs(_ text: String) -> [URL]? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: true)
        guard !lines.isEmpty else { return nil }
        var urls: [URL] = []
        for line in lines {
            var path = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.hasPrefix("file://") {
                guard let url = URL(string: path), url.isFileURL,
                      url.host == nil || url.host == "localhost" else { return nil }
                path = url.path
            } else {
                if path.count >= 2, let first = path.first, first == path.last, first == "\"" || first == "'" {
                    path = String(path.dropFirst().dropLast())
                }
                path = path.replacingOccurrences(of: "\\ ", with: " ")
            }
            let url = URL(fileURLWithPath: path)
            guard path.hasPrefix("/"),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true,
                  let file = try? FileHandle(forReadingFrom: url) else { return nil }
            let header = try? file.read(upToCount: 512)
            try? file.close()
            guard let header, !header.isEmpty,
                  (UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
                      || (!header.contains(0) && String(data: header, encoding: .utf8) != nil)) else { return nil }
            urls.append(url)
        }
        return urls.isEmpty ? nil : urls
    }
    /// Told when the editor becomes or stops being first responder.
    var responderChanged: ((Bool) -> Void)?
    /// Up and Down for a field that steps through something; see
    /// `GrowingComposerEditor.arrow`.
    var arrow: ((_ up: Bool) -> Bool)?

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { LaunchMetrics.mark(.composerFocused); responderChanged?(true) }
        return result
    }
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { mentions?.close(); history?.close(); mentionChanged?(); responderChanged?(false) }
        return result
    }
    override func layout() { super.layout(); mentionChanged?() }

    override func deleteBackward(_ sender: Any?) {
        if isEditable, !hasMarkedText(), shellPrefix == "!!", selectedRange() == NSRange(location: 0, length: 0) {
            shellPrefix = "!"
            didChangeText()
            return
        }
        super.deleteBackward(sender)
    }

    func insertMention(_ key: String? = nil) {
        guard let replacement = mentions?.replacement(in: string, key: key) else { return }
        mentions?.close()
        insertText(replacement.text, replacementRange: replacement.range)
        window?.makeFirstResponder(self)
        mentionChanged?()
    }

    func insertHistory(_ entry: ComposerHistoryState.Entry? = nil) {
        guard let entry = entry ?? history?.selected else { return }
        let draft: String
        switch entry {
        case .message(let value): draft = value.text
        case .bash(let value): draft = (value.excluded ? "!!" : "!") + value.command
        }
        history?.close()
        setDraftText(draft)
        setSelectedRange(NSRange(location: string.utf16.count, length: 0))
        didChangeText()
        window?.makeFirstResponder(self)
        mentionChanged?()
    }

    func retryHistory() {
        history?.retry(session: historySession, client: historyClient)
        mentionChanged?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, isEditable, !hasMarkedText(),
           [36, 76].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command {
            insertNewline(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    var cancel: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let plain = modifiers.isEmpty
        let queryTyping = modifiers.subtracting(.shift).isEmpty
        if isEditable, !hasMarkedText(), queryTyping, event.keyCode == 48, let focusDock {
            // Tab moves focus, not the caret or an inline picker selection.
            guard !event.isARepeat else { return }
            history?.close()
            mentions?.close()
            mentionChanged?()
            focusDock()
            return
        }
        if isEditable, history?.isOpen == true {
            // Option/dead-key input can enter marked-text composition. Do not
            // leave the picker visible while AppKit edits the hidden draft.
            guard !hasMarkedText(), queryTyping else {
                history?.close()
                mentionChanged?()
                super.keyDown(with: event)
                return
            }
            switch event.keyCode {
            case 126 where plain: history?.move(-1, session: historySession, client: historyClient)
            case 125 where plain: history?.move(1, session: historySession, client: historyClient)
            case 36 where plain, 76 where plain: insertHistory()
            case 53 where plain: history?.close()
            case 51 where history?.mode == .messages: history?.deleteQueryBackward()
            default:
                if history?.mode == .messages, let value = event.characters, !value.isEmpty,
                   value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) {
                    history?.appendQuery(value)
                } else {
                    super.keyDown(with: event)
                    return
                }
            }
            mentionChanged?(); return
        }
        if isEditable, !hasMarkedText(), plain, [125, 126].contains(event.keyCode),
           let arrow, arrow(event.keyCode == 126) { return }
        // Let NSTextView move within multiline (including wrapped) commands.
        // History recall starts only at the corresponding end of the draft.
        let caret = selectedRange()
        let atHistoryBoundary = caret.length == 0 &&
            (event.keyCode == 126 ? caret.location == 0 : caret.location == string.utf16.count)
        if isEditable, !hasMarkedText(), plain, [125, 126].contains(event.keyCode),
           !shellPrefix.isEmpty, atHistoryBoundary {
            mentions?.close()
            history?.openBash(session: historySession, query: string.trimmingCharacters(in: .whitespacesAndNewlines), client: historyClient)
            mentionChanged?(); return
        }
        if isEditable, !hasMarkedText(), plain, event.keyCode == 126,
           shellPrefix.isEmpty, string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if recallQueued?() == true { return }
            mentions?.close()
            history?.openMessages(session: historySession, client: historyClient)
            mentionChanged?(); return
        }
        if !hasMarkedText(), event.keyCode == 53, let cancel { cancel(); return }
        if isEditable, !hasMarkedText(), !shellPrefix.isEmpty, event.keyCode == 53,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            exitShell?(); return
        }
        if isEditable, !hasMarkedText(), shellPrefix.isEmpty, string.isEmpty,
           selectedRange() == NSRange(location: 0, length: 0), event.characters == "/",
           !modifiers.contains(.command), !modifiers.contains(.control), let openPalette {
            openPalette()
            return
        }

        if isEditable, !hasMarkedText(), mentions?.isOpen == true,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            switch event.keyCode {
            case 126: mentions?.move(-1)
            case 125: mentions?.move(1)
            case 36, 76: insertMention()
            case 53: mentions?.close()
            default: super.keyDown(with: event); return
            }
            mentionChanged?(); return
        }
        if isEditable, !hasMarkedText(), [36, 76].contains(event.keyCode) {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if modifiers.isEmpty { submit?(); return }
            if modifiers == .command { insertNewline(nil); return }
        }
        super.keyDown(with: event)
    }

    private func attachmentProviders(from items: [NSPasteboardItem]) -> [NSItemProvider] {
        items.compactMap { item in
            if let value = item.string(forType: .fileURL), let url = URL(string: value), url.isFileURL {
                return NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
            }
            let imageTypes = item.types.filter { UTType($0.rawValue)?.conforms(to: .image) == true }
            let preferred = [UTType.png.identifier, UTType.jpeg.identifier, UTType.gif.identifier]
            guard let type = preferred.compactMap({ name in imageTypes.first(where: { $0.rawValue == name }) }).first
                    ?? imageTypes.first,
                  let data = item.data(forType: type) else { return nil }
            return NSItemProvider(item: data as NSData, typeIdentifier: type.rawValue)
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !attachmentProviders(from: sender.draggingPasteboard.pasteboardItems ?? []).isEmpty else { return super.draggingEntered(sender) }
        attachmentDropTargeted?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        attachmentProviders(from: sender.draggingPasteboard.pasteboardItems ?? []).isEmpty ? super.draggingUpdated(sender) : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        attachmentDropTargeted?(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !attachmentProviders(from: sender.draggingPasteboard.pasteboardItems ?? []).isEmpty || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        attachmentDropTargeted?(false)
        let providers = attachmentProviders(from: sender.draggingPasteboard.pasteboardItems ?? [])
        if !providers.isEmpty { return attachmentDrop?(providers) ?? false }
        return super.performDragOperation(sender)
    }


    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let font else { return }
        (placeholder as NSString).draw(
            at: textContainerOrigin,
            withAttributes: [.font: font, .foregroundColor: placeholderColor]
        )
    }
}
