#if os(iOS)
import SwiftUI

/// The iPhone's sheet for a confirmation, typed answer, choice, guided
/// questions, or authorization.
struct PhoneInteractionDock<Detail: View, Field: View>: View {
    @Environment(\.conversationTheme) private var theme
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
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
        .animation(.snappy(duration: 0.2), value: flow.step)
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
            if flow.guided {
                Button("Skip questions", role: .cancel) { dock.cancel() }
                    .font(theme.font(size: 13))
                    .foregroundStyle(theme.muted)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .disabled(!enabled)
            }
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
                PhoneStepTrail(flow: flow)
                    .padding(.top, 9)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Question \(flow.step + 1) of \(flow.questions.count)")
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
                VStack(alignment: .leading, spacing: 6) {
                    Text("QUESTION \(flow.step + 1) OF \(flow.questions.count)")
                        .font(theme.font(size: 12, weight: .medium))
                        .tracking(0.6)
                        .foregroundStyle(theme.muted)
                        .accessibilityHidden(true)
                    Text(flow.question.prompt)
                        .font(theme.font(size: 16, weight: .semibold))
                        .foregroundStyle(theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !flow.question.detail.isEmpty {
                    dock.detail(flow.question.detail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let url = flow.authorizationURL {
                Link(url.absoluteString, destination: url)
                    .font(theme.font(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(dock.authorizationHint)
                    .font(theme.font(size: 13))
                    .foregroundStyle(theme.muted)
            }
            answer
        }
    }

    @ViewBuilder
    private var answer: some View {
        switch flow.mode {
        case .text:
            dock.answerField(submit: { dock.forward { flow.submitText() } }, back: { flow.back() })
        case .choice, .multiple:
            OptionList(flow: flow, enabled: enabled) { index in
                if flow.mode == .multiple {
                    dock.forward { flow.choose(index) }
                } else {
                    flow.cursor = index
                }
            }
        case .confirm, .unsupported:
            EmptyView()
        }
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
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
            case .text, .choice, .multiple:
                if flow.guided && flow.step > 0 {
                    DockButton(title: "Back", primary: false) { flow.back() }
                        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 110)
                        .disabled(flow.submitting)
                }
                if flow.guided && !flow.question.required {
                    DockButton(title: "Skip", primary: false) { dock.forward { flow.skip() } }
                        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 110)
                        .disabled(!enabled)
                }
                if let url = flow.authorizationURL {
                    DockButton(title: "Open", primary: false) { openURL(url) }
                        .disabled(flow.submitting)
                }
                DockButton(title: flow.guided && !flow.isLastStep ? "Next" : "Submit", primary: true, busy: flow.submitting) {
                    dock.forward { flow.next() }
                }
                // Waits for dictated words to arrive.
                .disabled(!enabled || dock.answerBusy)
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
    @Environment(\.conversationTheme) private var theme
    let flow: InteractionFlow
    let expand: () -> Void

    /// `flow` folded away; `expand` opens it again.
    public init(flow: InteractionFlow, expand: @escaping () -> Void) {
        self.flow = flow
        self.expand = expand
    }

    public var body: some View {
        glass(row)
            .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .onTapGesture(perform: expand)
            .gesture(DragGesture(minimumDistance: 24).onEnded { drag in
                if drag.translation.height < -40 { expand() }
            })
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("interaction-dock-collapsed")
    }

    private var row: some View {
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
                Text(flow.title)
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

    @ViewBuilder private func glass(_ content: some View) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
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
                let selected = multiple ? flow.answers[flow.step].choices.contains(option) : flow.cursor == index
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

/// One dash per guided question: done and current ones dark, the rest light.
private struct PhoneStepTrail: View {
    @Environment(\.conversationTheme) private var theme
    let flow: InteractionFlow

    var body: some View {
        HStack(spacing: 4) {
            ForEach(flow.questions.indices, id: \.self) { index in
                Capsule()
                    .fill(index <= flow.step ? theme.text : theme.border)
                    .frame(width: 18, height: 4)
            }
        }
    }
}
#endif
