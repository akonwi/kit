import KitConversationUI
import KitDictation
import SwiftUI

/// The interaction dock with Kit's Markdown, and an answer field that can be
/// dictated into. `finish` sends the answer, or with true cancels the request.
struct SessionInteractionDock: View {
    @Environment(\.mica) private var theme
    let flow: InteractionFlow
    let pendingCount: Int
    /// Whether the dock takes keyboard focus when it appears. It waits while
    /// another tile is focused.
    var takesFocus = true
    /// The tallest the dock may grow; past it the body scrolls.
    var maxHeight: CGFloat = .infinity
    var focusRequest: UUID?
    var returnFocus: (() -> Void)?
    /// Whether an authorization's redirect reaches Kit from any browser, not
    /// only its own.
    var anyBrowser = true
    /// Opens an authorization's page.
    var signIn: () -> Void = {}
    let finish: (Bool) -> Void
    @State private var ownDictation = DictationSlot()
    @Environment(\.dictationSlot) private var givenDictation
    /// Set when dictated words land in the answer, so the field comes back
    /// focused with the caret after them.
    @State private var dictatedInto = false
    @State private var editing = false

    /// A request and its question; a recording belongs to the one it was
    /// started on.
    private struct Page: Hashable {
        let flow: UUID
        let step: Int
    }

    var body: some View {
        InteractionDock(
            flow: flow, pendingCount: pendingCount, answerBusy: dictating, takesFocus: takesFocus,
            maxHeight: maxHeight,
            authorizationHint: "Approve access in \(anyBrowser ? "any browser on this Mac" : "Kit’s browser"), and Kit continues.",
            focusRequest: focusRequest, returnFocus: returnFocus,
            send: { finish(false) }, cancel: { finish(true) }, cancelFromKeyboard: cancelFromKeyboard,
            signIn: signIn
        ) { source in
            DockMarkdown(source: source)
        } field: { field in
            answerField(field)
        }
        .onChange(of: Page(flow: flow.id, step: flow.step)) {
            dictationSlot.reset()
            dictatedInto = false
        }
        .onDisappear { dictationSlot.reset() }
    }

    private func answerField(_ field: InteractionAnswerField) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                if #available(macOS 26, *), dictation.listening {
                    DictationStrip(dictation: dictation, done: finishDictation, size: 13).padding(.leading, 10)
                    DictationSquare(dictation: dictation, size: 22, done: finishDictation)
                } else {
                    InteractionTextInput(text: field.text, prompt: field.prompt,
                                         submit: { if !dictating { field.submit() } },
                                         previous: field.back,
                                         cancel: cancelFromKeyboard,
                                         autofocus: field.autofocus || dictatedInto,
                                         caretAtEnd: dictatedInto,
                                         focusRequest: field.focusRequest, returnFocus: field.returnFocus,
                                         editing: $editing)
                    if #available(macOS 26, *), dictates {
                        DictationMic(dictation: dictation, size: 24, iconSize: 13)
                    }
                }
            }
            .padding(.trailing, dictates ? 4 : 0)
            .micaFieldSurface(focused: editing && !dictating, focusColor: theme.focusBorder)
            .disabled(!field.enabled)
            if #available(macOS 26, *), dictation.hasNotice { DictationNotice(dictation: dictation) }
        }
        .onChange(of: field.text.wrappedValue) {
            if #available(macOS 26, *) { dictation.dismissProblem() }
        }
    }

    // MARK: Dictation

    private var dictationSlot: DictationSlot { givenDictation ?? ownDictation }

    @available(macOS 26, *)
    private var dictation: Dictation { dictationSlot.dictation }

    /// A typed answer can be dictated on macOS 26 and later.
    private var dictates: Bool {
        guard #available(macOS 26, *) else { return false }
        return flow.mode == .text
    }

    private var dictating: Bool {
        if #available(macOS 26, *) { return dictation.isActive }
        return false
    }

    private func cancelFromKeyboard() {
        if dictating { dictationSlot.reset() } else { finish(true) }
    }

    /// Stops recording and puts the words after what's typed.
    private func finishDictation() {
        guard #available(macOS 26, *) else { return }
        let flow = flow, step = flow.step
        dictation.finish { text in
            guard flow.step == step else { return }
            let current = flow.answers[step].text
            flow.answers[step].text = DictationText.join(
                current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : current, text)
            dictatedInto = true
        }
    }
}

/// Muted Markdown for request and question details; code blocks keep their
/// formatting.
private struct DockMarkdown: View {
    @Environment(\.mica) private var theme
    let source: String

    var body: some View {
        MarkdownView(source: source, size: 12)
            .environment(\.markdownTextStyle, MarkdownTextStyle(color: NSColor(theme.muted)))
            .environment(\.compactCodeBlocks, true)
    }
}
