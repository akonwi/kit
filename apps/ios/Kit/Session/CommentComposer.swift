import KitConversationUI
import KitDictation
import SwiftUI

extension View {
    /// The glass pill a message or a comment is written in. It grows with
    /// its text, its ends staying round.
    func composerPill() -> some View {
        padding(8)
            .frame(minHeight: 56)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }
}

/// The composer while it writes a comment. It works as it does for a
/// message: the mic gives its place to Send once there's text, and Send
/// saves the comment. ✕ at the start drops it. The placeholder says what
/// the comment is on, which stays selected on the screen above.
struct CommentComposer: View {
    /// What the comment is on: `Comment on lines 29–30`.
    let prompt: String
    @Binding var text: String
    let error: String?
    /// Shows a close button on the error when set.
    var dismissError: (() -> Void)?
    let canSave: Bool
    /// The comment is on its way to the server.
    var pending = false
    /// What Send is to VoiceOver: Comment, or Save for one already written.
    var saveLabel = "Comment"
    /// What its controls' accessibility identifiers start with.
    let identifier: String
    let cancel: () -> Void
    let save: () -> Void
    @Environment(SessionDictation.self) private var sessions: SessionDictation?
    @AppStorage(ComposerControlStyle.storageKey) private var controlStyle = ComposerControlStyle.hold
    @FocusState private var focused: Bool
    @State private var dictation = Dictation(engine: DictationSupport.engine)
    @State private var press = DictationPress()

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// One recording runs at a time, and a session's composer may have it.
    private var mic: Bool { empty && !pending && sessions?.active == nil }

    var body: some View {
        VStack(spacing: 8) {
            status.padding(.horizontal, 8)
            HStack(alignment: .bottom, spacing: 4) {
                if dictation.phase == .recording || dictation.phase == .transcribing {
                    DictationStrip(dictation: dictation, hint: DictationStrip.Hint(press))
                } else {
                    close
                    field
                }
                ComposerControl(style: controlStyle,
                                main: .resolve(dictating: dictation.isActive, micInSendSlot: mic,
                                               action: pending ? .waiting : .send(enabled: canSave)),
                                more: nil, dictation: dictation, press: $press,
                                sendLabel: saveLabel, sendIdentifier: "\(identifier)-save",
                                send: save, stop: {}, sendDictation: saveDictation)
            }
            .composerPill()
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
        .onAppear { focused = true }
        .dictationLifecycle(dictation)
        .onChange(of: dictation.isActive) { _, active in
            if active { focused = false }
        }
        .onChange(of: text) { dictation.dismissProblem() }
    }

    @ViewBuilder private var status: some View {
        if dictation.phase == .preparing(installing: true) {
            DictationReadyLine()
        } else if let problem = dictation.problem {
            DictationProblemLine(problem: problem, dismiss: dictation.dismissProblem)
        } else if let error {
            NoticeLine(text: error, dismiss: dismissError)
        }
    }

    /// Drops the comment, or the recording while the mic gets ready.
    private var close: some View {
        Button { if dictation.isPreparing { dictation.cancel() } else { cancel() } } label: {
            Image(systemName: "xmark")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(pending ? Theme.border : Theme.text)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(pending)
        .accessibilityLabel(dictation.isPreparing ? "Cancel dictation" : "Cancel comment")
        .accessibilityIdentifier("\(identifier)-cancel")
    }

    private var field: some View {
        TextField(prompt, text: $text, axis: .vertical)
            .font(.system(size: 17))
            .foregroundStyle(pending ? Theme.muted : Theme.text)
            .lineLimit(1...6)
            .focused($focused)
            .disabled(pending || dictation.isActive)
            .padding(.vertical, 9)
            .accessibilityLabel(prompt)
            .accessibilityIdentifier("\(identifier)-field")
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
    }

    /// Dictated words are the whole comment, since the mic shows only while
    /// it's empty. If they can't be saved they wait in the field.
    private func saveDictation(_ words: String) {
        text = words
        save()
    }
}
