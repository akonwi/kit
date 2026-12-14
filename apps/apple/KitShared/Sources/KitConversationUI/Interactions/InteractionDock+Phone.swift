#if os(iOS)
import SwiftUI

/// The iPhone's dock, in the composer's place: a confirmation, a typed
/// answer, a choice, guided questions, or an authorization. The transcript
/// stays readable above it.
struct PhoneInteractionDock<Detail: View, Field: View>: View {
    @Environment(\.conversationTheme) private var theme
    @Environment(\.openURL) private var openURL
    let dock: InteractionDock<Detail, Field>

    private var flow: InteractionFlow { dock.flow }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
                // A swipe down on the header folds it away to read the
                // transcript; the content below may scroll.
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 16).onEnded { drag in
                    if drag.translation.height > 40, abs(drag.translation.width) < drag.translation.height {
                        dock.collapse?()
                    }
                })
            content
            if let error = flow.error {
                Text(error)
                    .font(theme.font(size: 14))
                    .foregroundStyle(theme.danger)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
            if flow.guided {
                Button("Skip questions", role: .cancel) { dock.cancel() }
                    .font(theme.font(size: 13))
                    .foregroundStyle(theme.muted)
                    .frame(maxWidth: .infinity)
                    .disabled(!enabled)
            }
        }
        .padding(16)
        .background(theme.panel, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(theme.border, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 20, y: -4)
        .animation(.snappy(duration: 0.2), value: flow.step)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("interaction-dock")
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
                        .padding(.top, -3)
                }
                if flow.mode != .unsupported {
                    Button { dock.cancel() } label: {
                        Image(systemName: "xmark")
                            .font(theme.font(size: 12, weight: .semibold))
                            .foregroundStyle(theme.muted)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, -3)
                    .disabled(!enabled)
                    .accessibilityLabel("Cancel request")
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
                // Wide code and tables scroll sideways inside it.
                CappedScroll(maxHeight: flow.guided ? 160 : detailHeight) {
                    dock.detail(flow.detail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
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
                    CappedScroll(maxHeight: detailHeight) {
                        dock.detail(flow.question.detail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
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

    /// How tall the detail grows before it scrolls: taller when nothing
    /// but the buttons follows it.
    private var detailHeight: CGFloat {
        switch flow.mode {
        case .confirm, .unsupported: 320
        case .text, .choice, .multiple: 220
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
        HStack(spacing: 10) {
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
                        .frame(maxWidth: 110)
                        .disabled(flow.submitting)
                }
                if flow.guided && !flow.question.required {
                    DockButton(title: "Skip", primary: false) { dock.forward { flow.skip() } }
                        .frame(maxWidth: 110)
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
        return DockButton(title: label, primary: primary, busy: primary && flow.submitting) {
            dock.forward { flow.confirm(value) }
        }
        .disabled(!enabled)
    }
}

/// A request's title or question, wrapped in full. A very long one scrolls
/// after six lines rather than pushing the answer off the screen.
private struct DockTitle: View {
    @Environment(\.conversationTheme) private var theme
    let text: String

    var body: some View {
        CappedScroll(maxHeight: 132) {
            Text(text)
                .font(theme.font(size: 17, weight: .semibold))
                .foregroundStyle(theme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Content at its own height up to `maxHeight`, then scrolling. Until it
/// overflows it doesn't scroll, so a swipe on it reaches the dock.
private struct CappedScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var overflows = false

    var body: some View {
        ScrollView {
            content.fixedSize(horizontal: false, vertical: true)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDisabled(!overflows)
        .scrollIndicatorsFlash(trigger: overflows)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.height > geometry.containerSize.height + 0.5
        } action: { _, overflowing in
            overflows = overflowing
        }
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Folds the dock into its pill.
private struct CollapseButton: View {
    @Environment(\.conversationTheme) private var theme
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(theme.font(size: 13, weight: .semibold))
                .foregroundStyle(theme.muted)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show the transcript")
        .accessibilityIdentifier("collapse-dock")
    }
}

/// A folded request in the composer's place: what it waits on, and Answer to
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

/// A full-width capsule button: black for the answer that leads, grey for the other.
private struct DockButton: View {
    @Environment(\.conversationTheme) private var theme
    let title: String
    let primary: Bool
    var busy = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(busy ? 0 : 1)
                if busy { ProgressView().controlSize(.small).tint(primary ? theme.surface : theme.text) }
            }
            .font(theme.font(size: 17, weight: .semibold))
            .foregroundStyle(primary ? theme.surface : theme.text)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(primary ? theme.text : theme.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(primary ? .clear : theme.border, lineWidth: 0.5))
            .opacity(isEnabled || busy ? 1 : 0.4)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

/// The options of a choice: radio buttons for one, checkboxes for several.
private struct OptionList: View {
    @Environment(\.conversationTheme) private var theme
    let flow: InteractionFlow
    let enabled: Bool
    let tap: (Int) -> Void

    var body: some View {
        let question = flow.question
        let rows = VStack(spacing: 0) {
            ForEach(Array(question.options.enumerated()), id: \.element) { index, option in
                if index > 0 { Divider().padding(.leading, 48) }
                Button { tap(index) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        mark(selected(index, option))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(question.optionLabels[option] ?? option)
                                .font(theme.font(size: 17))
                                .foregroundStyle(theme.text)
                            if let detail = question.optionDetails[option], !detail.isEmpty {
                                Text(detail)
                                    .font(theme.font(size: 13))
                                    .foregroundStyle(theme.muted)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .accessibilityAddTraits(selected(index, option) ? .isSelected : [])
            }
        }
        .background(theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        // Long lists scroll inside the dock.
        if question.options.count > 5 {
            ScrollView { rows }.frame(maxHeight: 300)
        } else {
            rows
        }
    }

    private func selected(_ index: Int, _ option: String) -> Bool {
        flow.mode == .multiple ? flow.answers[flow.step].choices.contains(option) : flow.cursor == index
    }

    @ViewBuilder
    private func mark(_ on: Bool) -> some View {
        if flow.mode == .multiple {
            Image(systemName: on ? "checkmark.square.fill" : "square")
                .font(theme.font(size: 20))
                .foregroundStyle(on ? theme.text : theme.strongBorder)
                .frame(width: 22)
        } else {
            ZStack {
                Circle().strokeBorder(on ? theme.text : theme.strongBorder, lineWidth: on ? 6 : 1.5)
            }
            .frame(width: 22, height: 22)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 6 }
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
