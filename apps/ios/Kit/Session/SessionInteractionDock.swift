import KitConversationUI
import KitDictation
import SwiftUI

/// A request the session is waiting on, in the composer's place, with Kit's
/// Markdown and an answer field that can be dictated into. The transcript
/// stays readable above it.
struct SessionInteractionDock: View {
    let flow: InteractionFlow
    let interactions: SessionInteractions
    @FocusState private var typing: Bool
    @State private var dictation = Dictation(engine: DictationSupport.engine)

    var body: some View {
        InteractionDock(
            flow: flow, pendingCount: interactions.flows.count, enabled: interactions.live,
            answerBusy: dictation.isActive,
            send: { interactions.send(flow) }, cancel: { interactions.cancel(flow) },
            collapse: { interactions.collapsed = true }
        ) { source in
            MarkdownBlocks(source: source)
        } field: { field in
            answer(field)
        }
    }

    @ViewBuilder
    private func answer(_ field: InteractionAnswerField) -> some View {
        if !field.pastesAddress {
            // A typed answer can be dictated; a pasted address can't.
            VStack(alignment: .leading, spacing: 6) {
                FieldDictation(dictation: dictation, enabled: field.enabled, fill: fillAnswer) {
                    textField(field)
                }
                .padding(.leading, 14)
                .padding(.trailing, 6)
                .frame(minHeight: 44)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                if let problem = dictation.problem {
                    DictationProblemLine(problem: problem, dismiss: dictation.dismissProblem)
                }
            }
            .dictationLifecycle(dictation)
            .onChange(of: dictation.isActive) { _, active in
                if active { typing = false }
            }
            .onChange(of: field.text.wrappedValue) { dictation.dismissProblem() }
            .onChange(of: flow.step) { dictation.cancel() }
        } else {
            textField(field)
                .padding(.horizontal, 14)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func textField(_ field: InteractionAnswerField) -> some View {
        TextField(field.prompt, text: field.text, axis: .vertical)
            .font(.system(size: 17))
            .lineLimit(1...5)
            .focused($typing)
            .textInputAutocapitalization(field.pastesAddress ? .never : .sentences)
            .autocorrectionDisabled(field.pastesAddress)
            .padding(.vertical, 11)
            .disabled(!field.enabled)
            .accessibilityIdentifier("interaction-text")
    }

    /// Puts dictated words in the answer, after what's typed.
    private func fillAnswer(_ text: String) {
        let current = flow.answers[flow.step].text
        flow.answers[flow.step].text = DictationText.join(
            current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : current, text)
    }
}
