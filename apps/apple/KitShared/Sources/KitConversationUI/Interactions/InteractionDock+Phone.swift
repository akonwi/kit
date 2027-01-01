#if os(iOS)
import SwiftUI

/// The iPhone's sheet for a confirmation, typed answer, choice, guided
/// questions, or authorization.
struct PhoneInteractionDock<Detail: View, Field: View>: View {
    @Environment(\.conversationTheme) private var theme
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var goingBack = false
    let dock: InteractionDock<Detail, Field>

    private var flow: InteractionFlow { dock.flow }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    content
                }
                .padding(20)
                // A stacked footer can otherwise consume the whole viewport above the keyboard.
                if typeSize.isAccessibilitySize { footer }
            }
            .scrollBounceBehavior(.basedOnSize)
            .modifier(ClearSheetScrollEdges())
            .accessibilityIdentifier("interaction-dock-viewport")

            if !typeSize.isAccessibilitySize { footer }
        }
        .padding(.top, 12)
        .presentationBackground(theme.panel)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: flow.step)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("interaction-dock")
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if let error = flow.error {
                Text(error)
                    .font(theme.font(size: 14))
                    .foregroundStyle(theme.danger)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            actions
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .overlay(alignment: .top) { Divider().overlay(theme.border) }
    }

    private var enabled: Bool { dock.enabled && !flow.submitting }

    // MARK: Header

    @ViewBuilder
    private var header: some View {
        if flow.guided {
            // The set's title, then under it what it says and each question.
            HStack(alignment: .top, spacing: 10) {
                DockTitle(text: flow.title)
                PhoneStepTrail(flow: flow, revisit: revisit)
                    .padding(.top, 9)
                if let collapse = dock.collapse {
                    CollapseButton(action: collapse)
                        .padding(-8) // A 44 pt button in the header’s 28 pt slot.
                        .padding(.top, -3)
                }
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                Text("?")
                    .font(theme.font(size: 12, weight: .bold))
                    .foregroundStyle(theme.surface)
                    .frame(width: 20, height: 20)
                    .background(theme.warning, in: Circle())
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                // The title wraps at the full width it can have, with what
                // asks below it.
                VStack(alignment: .leading, spacing: 3) {
                    DockTitle(text: flow.title)
                    if flow.source != nil || dock.pendingCount > 1 {
                        HStack(spacing: 8) {
                            if let plugin = flow.source {
                                Text(plugin)
                                    .font(theme.font(size: 12, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            if dock.pendingCount > 1 {
                                Text("1 of \(dock.pendingCount)")
                                    .font(theme.font(size: 12))
                            }
                        }
                        .foregroundStyle(theme.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let collapse = dock.collapse {
                    CollapseButton(action: collapse)
                        .padding(-8) // A 44 pt button in the header’s 28 pt slot.
                        .padding(.top, -3)
                }
            }
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let unsupported = flow.unsupported {
            Label(unsupported, systemImage: "exclamationmark.circle")
                .font(theme.font(size: 14))
                .foregroundStyle(theme.danger)
        } else {
            if !flow.detail.isEmpty {
                // Wide code and tables can still scroll sideways within the message.
                dock.detail(flow.detail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if flow.guided {
                guidedQuestion
                    .id(flow.step)
                    .transition(reduceMotion ? .identity : .push(from: goingBack ? .leading : .trailing))
            }
            if let url = flow.authorizationURL, let signIn = dock.signIn {
                Button(action: signIn) {
                    HStack(spacing: 6) {
                        Image(systemName: "link").font(theme.font(size: 14)).accessibilityHidden(true)
                        Text(url.absoluteString)
                            .font(theme.font(size: 15))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundStyle(theme.accent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled || dock.signingIn)
                Text("Approve access in the browser to return to Kit.")
                    .font(theme.font(size: 15))
                    .foregroundStyle(theme.muted)
            } else if let url = flow.authorizationURL {
                Link(url.absoluteString, destination: url)
                    .font(theme.font(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(dock.authorizationHint)
                    .font(theme.font(size: 13))
                    .foregroundStyle(theme.muted)
            }
            if !flow.guided && dock.signIn == nil { answer }
        }
    }

    private var canNavigate: Bool { enabled && !dock.answerBusy }

    private func revisit(_ page: Int) {
        guard canNavigate, page >= 0, page < flow.step else { return }
        goingBack = true
        flow.show(page)
    }

    private func advance() {
        guard canNavigate else { return }
        goingBack = false
        dock.forward { flow.advancePhoneQuestion() }
    }

    private var guidedQuestion: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("QUESTION \(flow.step + 1) OF \(flow.questions.count)")
                    .font(.caption.weight(.medium)).tracking(0.6)
                    .foregroundStyle(theme.muted)
                Text(flow.question.prompt)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .simultaneousGesture(pageSwipe)
            .accessibilityElement(children: .combine)
            .accessibilityActions {
                if canNavigate && flow.step > 0 {
                    Button("Previous question") { revisit(flow.step - 1) }
                }
                if canNavigate && flow.phoneAction != nil {
                    Button(flow.isLastStep ? "Submit" : "Next question", action: advance)
                }
            }
            if !flow.question.detail.isEmpty {
                dock.detail(flow.question.detail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Panning code or positioning a caret must never submit an answer.
            if flow.mode == .text {
                answer
            } else {
                answer.contentShape(Rectangle()).simultaneousGesture(pageSwipe)
            }
        }
    }

    private var pageSwipe: some Gesture {
        DragGesture(minimumDistance: 24).onEnded { gesture in
            let delta = gesture.translation
            guard abs(delta.width) > max(60, 2 * abs(delta.height)) else { return }
            if delta.width > 0 { revisit(flow.step - 1) } else { advance() }
        }
    }

    @ViewBuilder
    private var answer: some View {
        switch flow.mode {
        case .text:
            dock.answerField(submit: { dock.forward { flow.submitText() } }, back: { flow.back() })
        case .confirm where !flow.guided, .unsupported:
            EmptyView()
        case .choice, .multiple, .confirm:
            OptionList(flow: flow, enabled: enabled) { index in
                if flow.guided {
                    flow.selectPhoneAnswer(index)
                } else if flow.mode == .multiple {
                    dock.forward { flow.choose(index) }
                } else {
                    flow.cursor = index
                }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        if flow.guided && flow.mode != .unsupported {
            DockButton(title: flow.phoneAction ?? (flow.isLastStep ? "Submit" : "Next"),
                       primary: true, busy: flow.submitting, action: advance)
                .disabled(!canNavigate || flow.phoneAction == nil)
        } else {
            layout {
                switch flow.mode {
                case .unsupported:
                    DockButton(title: "Cancel request", primary: true, busy: flow.submitting) { dock.cancel() }
                        .disabled(!enabled)
                case .confirm:
                    // Without a default choice the affirmative answer leads.
                    let affirmative = !flow.offersChoice || flow.confirming
                    confirmButton(false, primary: !affirmative)
                    confirmButton(true, primary: affirmative)
                case .text where dock.signIn != nil:
                    DockButton(title: flow.error == nil ? "Continue" : "Try Again", primary: true,
                               busy: flow.submitting || dock.signingIn) { dock.signIn?() }
                        .disabled(!enabled || dock.signingIn)
                case .text, .choice, .multiple:
                    if let url = flow.authorizationURL {
                        DockButton(title: "Open", primary: false) { openURL(url) }
                            .disabled(flow.submitting)
                    }
                    DockButton(title: "Submit", primary: true, busy: flow.submitting) {
                        dock.forward { flow.next() }
                    }
                    // Waits for dictated words to arrive.
                    .disabled(!enabled || dock.answerBusy)
                }
            }
        }
    }

    private func confirmButton(_ value: Bool, primary: Bool) -> some View {
        let label = flow.question.optionLabels[value ? "true" : "false"] ?? (value ? "Yes" : "No")
        return DockButton(title: label, primary: primary, busy: flow.submittingConfirmation(value)) {
            dock.forward { flow.confirm(value) }
        }
        .disabled(!enabled)
    }
}

extension InteractionFlow {
    /// Selecting on the phone edits an answer without advancing. A cursor alone
    /// is not a selection, and optional radio answers can be cleared again.
    func selectPhoneAnswer(_ index: Int) {
        guard guided, !submitting, question.options.indices.contains(index) else { return }
        if mode == .multiple { _ = choose(index); return }
        guard mode == .choice || mode == .confirm else { return }
        cursor = index
        let option = question.options[index]
        let clear = !question.required && answers[step].choices.contains(option)
        answers[step] = Answer(choices: clear ? [] : [option])
    }

    private var emptyPhoneAnswer: Bool {
        let answer = answers[step]
        return mode == .text ? answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             : answer.choices.isEmpty
    }

    var phoneAction: String? {
        guard guided, mode != .unsupported else { return nil }
        if emptyPhoneAnswer { return question.required ? nil : "Skip" }
        return isLastStep ? "Submit" : "Next"
    }

    func advancePhoneQuestion() -> Bool {
        guard !submitting, phoneAction != nil else { return false }
        return emptyPhoneAnswer ? skip() : next()
    }
}

/// The app targets iOS 26, but the shared presentation package also supports older iOS.
private struct ClearSheetScrollEdges: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.scrollEdgeEffectHidden(true, for: .all)
        } else {
            content
        }
    }
}

/// A request's title or question, wrapped in full.
private struct DockTitle: View {
    @Environment(\.conversationTheme) private var theme
    let text: String

    var body: some View {
        Text(text)
            .font(theme.font(size: 17, weight: .semibold))
            .foregroundStyle(theme.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Folds the dock into its pill.
struct CollapseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ConversationIconView(.caretDown, size: 14)
        }
        .buttonStyle(MicaIconButtonStyle())
        .accessibilityLabel("Show the transcript")
        .accessibilityIdentifier("collapse-dock")
    }
}

/// A folded request above the composer: what it waits on, and Answer to
/// open it again.
public struct CollapsedInteractionDock: View {
    let flow: InteractionFlow
    let expand: () -> Void

    /// `flow` folded away; `expand` opens it again.
    public init(flow: InteractionFlow, expand: @escaping () -> Void) {
        self.flow = flow
        self.expand = expand
    }

    public var body: some View {
        glass(PendingRequestRow(title: flow.title, expand: expand))
            .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .onTapGesture(perform: expand)
            .gesture(DragGesture(minimumDistance: 24).onEnded { drag in
                if drag.translation.height < -40 { expand() }
            })
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("interaction-dock-collapsed")
    }

    @ViewBuilder private func glass(_ content: some View) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
    }
}

/// The folded request's content, inside the native glass.
struct PendingRequestRow: View {
    @Environment(\.conversationTheme) private var theme
    let title: String
    let expand: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("?")
                .font(theme.font(size: 12, weight: .bold))
                .foregroundStyle(theme.surface)
                .frame(width: 20, height: 20)
                .background(theme.warning, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Waiting for you")
                    .font(theme.font(size: 15, weight: .semibold))
                    .foregroundStyle(theme.text)
                Text(title)
                    .font(theme.font(size: 13))
                    .foregroundStyle(theme.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: expand) {
                Text("Answer")
                    .font(theme.font(size: 15, weight: .semibold))
                    .foregroundStyle(theme.surface)
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .background(theme.text, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("expand-dock")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(minHeight: 56)
    }
}

/// The options of a choice: radio buttons for one, checkboxes for several.
struct OptionList: View {
    @Environment(\.conversationTheme) private var theme
    @ScaledMetric(relativeTo: .body) private var labelSize = 17.0
    @ScaledMetric(relativeTo: .subheadline) private var detailSize = 14.0
    let flow: InteractionFlow
    let enabled: Bool
    let tap: (Int) -> Void

    var body: some View {
        let question = flow.question
        let multiple = flow.mode == .multiple
        VStack(spacing: 0) {
            ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                let selected = (multiple || flow.guided) ? flow.answers[flow.step].choices.contains(option) : flow.cursor == index
                if index > 0 {
                    Rectangle().fill(theme.border).frame(height: 0.5)
                        .padding(.leading, MicaChoiceMark.size + 14)
                }
                Button { tap(index) } label: {
                    HStack(alignment: .top, spacing: 14) {
                        MicaChoiceMark(multiple: multiple, selected: selected)
                        // The rounded system line boxes leave 5 px of the 39 pt text block at 3×.
                        VStack(alignment: .leading, spacing: 5.0 / 3) {
                            Text(question.optionLabels[option] ?? option)
                                .font(theme.font(size: labelSize))
                                .foregroundStyle(theme.text)
                            if let detail = question.optionDetails[option], !detail.isEmpty {
                                Text(detail)
                                    .font(theme.font(size: detailSize))
                                    .foregroundStyle(theme.muted)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

/// A single enlarged target maps taps to the nearest earlier dot. The count
/// on a long questionnaire takes the reader back one page at a time.
private struct PhoneStepTrail: View {
    let flow: InteractionFlow
    let revisit: (Int) -> Void

    var body: some View {
        let count = flow.questions.count
        MicaPageDots(page: flow.step, count: count)
            .padding(.vertical, (44 - MicaPageDots.diameter) / 2)
            .contentShape(Rectangle())
            .onTapGesture { location in
                let stride = MicaPageDots.diameter + MicaPageDots.spacing
                let index = Int((location.x + MicaPageDots.spacing / 2) / stride)
                revisit(count > MicaPageDots.limit ? flow.step - 1 : index)
            }
            .padding(.vertical, -(44 - MicaPageDots.diameter) / 2)
    }
}
#endif
