#if os(macOS)
import SwiftUI

/// The Mac's dock, above the composer: a header with what's being
/// asked, the detail and answer, then buttons. Keys follow the TUI's dock;
/// only keys a person wouldn't guess, y and n, are shown.
struct DeskInteractionDock<Detail: View, Field: View>: View {
    @Environment(\.conversationTheme) private var theme
    @Environment(\.conversationChrome) private var chrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    let dock: InteractionDock<Detail, Field>
    @FocusState private var focused: Bool
    @State private var textFocusRequest: UUID?
    @State private var textFocusPage: Page?
    @State private var bodyHeight: CGFloat = 0
    /// Which way the last move went, so pages slide the way the questions run.
    @State private var direction = Direction.forward

    enum Direction { case forward, backward }

    /// Header and footer, which never scroll.
    private static var chromeHeight: CGFloat { headerHeight + footerHeight + 2 }

    private static var headerHeight: CGFloat { 38 }
    private static var footerHeight: CGFloat { 44 }

    /// What the dock shows: a request and its question. Changing it swaps
    /// the body and animates the height.
    private struct Page: Hashable {
        let flow: UUID
        let step: Int
    }
    private var flow: InteractionFlow { dock.flow }
    private var page: Page { Page(flow: flow.id, step: flow.step) }
    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.2) }

    var body: some View {
        VStack(spacing: 0) {
            header
            DockRule()
            chrome.scrollVertically(
                ZStack(alignment: .top) {
                    content
                        .id(page)
                        // Forward slides in from the trailing edge; Back the other way.
                        .transition(reduceMotion ? .opacity
                                    : .push(from: direction == .forward ? .trailing : .leading).combined(with: .opacity))
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            // The first measurement sets the size; later ones animate to it.
                            if bodyHeight == 0 { bodyHeight = height }
                            else { withAnimation(motion) { bodyHeight = height } }
                        }
                }
            )
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(bodyHeight, max(44, dock.maxHeight - Self.chromeHeight)))
            if let error = flow.error {
                DockRule()
                Text(error).font(theme.font(size: 12)).foregroundStyle(theme.danger).lineLimit(3)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if hasFooter {
                DockRule()
                footer
            }
        }
        .foregroundStyle(theme.text)
        .background(theme.panel, in: RoundedRectangle(cornerRadius: 4))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(focused ? theme.strongBorder : theme.border))
        // A text question focuses its field instead.
        .focusable(flow.mode != .text)
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(phases: .down, action: handle)
        .onTapGesture { if flow.mode != .text { focused = true } }
        .animation(motion, value: page)
        .onChange(of: dock.focusRequest) {
            if dock.focusRequest != nil { takeKeyboardFocus() }
        }
        .task(id: page) {
            guard dock.takesFocus, flow.mode != .text else { return }
            await Task.yield()
            focused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(flow.title)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            ConversationIconView(.question, size: 15).foregroundStyle(theme.warning)
            ZStack(alignment: .leading) {
                Text(flow.title).font(theme.font(size: 13, weight: .semibold)).lineLimit(1)
                    .id(flow.id).transition(.opacity)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                if let source = flow.source {
                    Text(source).font(theme.font(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
                        .lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(theme.text.opacity(0.06), in: Capsule())
                }
                if flow.guided { DeskStepTrail(flow: flow) }
                if dock.pendingCount > 1 {
                    Text("1 of " + String(dock.pendingCount)).font(theme.font(size: 11)).foregroundStyle(theme.muted)
                }
            }
            Button { dock.cancel() } label: {
                ConversationIconView(.x, size: 12)
            }
            .buttonStyle(MicaIconButtonStyle())
            .disabled(flow.submitting)
            .help("Cancel request").accessibilityLabel("Cancel request")
        }
        .padding(.leading, 12).padding(.trailing, 8).frame(height: Self.headerHeight)
    }

    // MARK: Body

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let unsupported = flow.unsupported {
                HStack(spacing: 8) {
                    ConversationIconView(.warningCircle, size: 12)
                    Text(unsupported).font(theme.font(size: 12))
                }.foregroundStyle(theme.danger)
            } else {
                if !flow.detail.isEmpty { dock.detail(flow.detail) }
                if let url = flow.authorizationURL {
                    Link(url.absoluteString, destination: url)
                        .font(theme.font(size: 12)).lineLimit(1).truncationMode(.middle)
                    Text(dock.authorizationHint)
                        .font(theme.font(size: 12)).foregroundStyle(theme.muted)
                }
                if flow.guided {
                    Text(flow.question.prompt).font(theme.font(size: 13, weight: .medium))
                    if !flow.question.detail.isEmpty { dock.detail(flow.question.detail) }
                }
                answer
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var answer: some View {
        switch flow.mode {
        case .text:
            dock.answerField(submit: { forward(fromField: true) { flow.submitText() } },
                             back: { backward(fromField: true) },
                             focusRequest: textFocusPage == page ? textFocusRequest : nil)
        case .choice, .multiple:
            DockOptionList(flow: flow) { index in
                focused = true
                forward { flow.choose(index) }
            }
        case .confirm, .unsupported:
            EmptyView()
        }
    }

    // MARK: Footer

    /// A plain single choice answers on click or Return, so it has no footer.
    private var hasFooter: Bool { !(flow.mode == .choice && !flow.guided) }

    private var footer: some View {
        HStack(spacing: 12) {
            HStack {
                if flow.guided && flow.step > 0 {
                    Button { backward() } label: {
                        HStack(spacing: 4) {
                            ConversationIconView(.caretLeft, size: 10)
                            Text("Back")
                        }
                    }
                    .buttonStyle(MicaActionStyle(kind: .plain)).disabled(flow.submitting)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                if flow.guided && !flow.question.required && flow.mode != .unsupported {
                    Button("Skip") { forward { flow.skip() } }
                        .buttonStyle(MicaActionStyle(kind: .plain)).disabled(flow.submitting)
                }
                actions
            }
        }
        .padding(.leading, 12).padding(.trailing, 8).frame(height: Self.footerHeight)
    }

    @ViewBuilder private var actions: some View {
        switch flow.mode {
        case .unsupported:
            Button("Cancel") { dock.cancel() }.buttonStyle(MicaActionStyle(kind: .secondary))
        case .confirm:
            // Without a default choice the affirmative answer leads.
            let affirmative = !flow.offersChoice || flow.confirming
            confirmButton(false, primary: !affirmative)
            confirmButton(true, primary: affirmative)
        case .text:
            if let url = flow.authorizationURL {
                Button("Open") { openURL(url) }
                    .buttonStyle(MicaActionStyle(kind: .secondary)).disabled(flow.submitting)
            }
            primary(flow.guided && !flow.isLastStep ? "Next" : "Submit") { forward { flow.submitText() } }
                .disabled(dock.answerBusy)
        case .choice, .multiple:
            primary(flow.isLastStep ? "Submit" : "Next") { forward { flow.next() } }
        }
    }

    private func confirmButton(_ value: Bool, primary: Bool) -> some View {
        let label = flow.question.optionLabels[value ? "true" : "false"] ?? (value ? "Yes" : "No")
        return DockButton(title: label, primary: primary, key: value ? "y" : "n", busy: flow.submittingConfirmation(value)) {
            forward { flow.confirm(value) }
        }
        .disabled(flow.submitting)
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        DockButton(title: title, primary: true, busy: flow.submitting, action: action)
    }

    // MARK: Keys

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        if press.key == .tab, press.modifiers.subtracting(.shift).isEmpty, let returnFocus = dock.returnFocus {
            returnFocus()
            return .handled
        }
        guard !flow.submitting, !press.modifiers.contains(.command) else { return .ignored }
        if press.key == .escape { dock.cancelFromKeyboard(); return .handled }
        let key = press.characters.lowercased()
        if flow.guided, press.modifiers.isEmpty {
            if press.key == .pageUp { backward(); return .handled }
            if press.key == .pageDown { forward { flow.next() }; return .handled }
        }
        switch flow.mode {
        case .confirm:
            if key == "y" { forward { flow.confirm(true) }; return .handled }
            if key == "n" { forward { flow.confirm(false) }; return .handled }
            guard flow.offersChoice else { return .ignored }
            if [.leftArrow, .rightArrow].contains(press.key) { flow.confirming.toggle(); return .handled }
            if press.key == .return { forward { flow.confirm(flow.confirming) }; return .handled }
        case .choice, .multiple:
            if press.key == .upArrow { flow.move(-1); return .handled }
            if press.key == .downArrow { flow.move(1); return .handled }
            // An option's letter answers with it, or toggles it in a multiple choice.
            if let index = DockOptionList.index(forKey: key, count: flow.question.options.count) {
                forward { flow.choose(index) }; return .handled
            }
            if flow.mode == .choice, press.key == .return || press.key == .space {
                forward { flow.choose(flow.cursor) }; return .handled
            }
            if press.key == .space { _ = flow.choose(flow.cursor); return .handled }
            if press.key == .return { forward { flow.continueMultiple() }; return .handled }
        case .text, .unsupported:
            break
        }
        return .ignored
    }

    private func takeKeyboardFocus() {
        if flow.mode == .text {
            textFocusPage = page
            textFocusRequest = UUID()
        } else {
            focused = true
        }
    }

    /// Answers, skips, and Next move forward; a next request also arrives as
    /// a forward move.
    private func forward(fromField: Bool = false, _ action: @escaping () -> Bool) {
        let dock = dock
        let keepFocus = fromField || focused
        go(.forward, keepFocus: keepFocus) {
            dock.forward {
                let ready = action()
                // The answer can disappear or become disabled while it sends.
                if ready, keepFocus { dock.returnFocus?() }
                return ready
            }
        }
    }

    private func backward(fromField: Bool = false) {
        let flow = flow
        go(.backward, keepFocus: fromField || focused) { flow.back() }
    }

    /// An outgoing page keeps the transition it last rendered with, so a
    /// reversal renders the new direction once before the page changes.
    private func go(_ direction: Direction, keepFocus: Bool, _ perform: @escaping () -> Void) {
        let oldPage = page
        let move = {
            perform()
            if keepFocus, oldPage != page { takeKeyboardFocus() }
        }
        guard direction != self.direction else { move(); return }
        self.direction = direction
        DispatchQueue.main.async { move() }
    }
}

/// A one-point line between the dock's parts.
private struct DockRule: View {
    @Environment(\.conversationTheme) private var theme
    var body: some View { Rectangle().fill(theme.border).frame(height: 1) }
}

/// Answered, current, and remaining questions: ● ◉ ○ in the TUI. Long
/// questionnaires show a count instead.
private struct DeskStepTrail: View {
    @Environment(\.conversationTheme) private var theme
    let flow: InteractionFlow

    var body: some View {
        Group {
            if flow.questions.count > 8 {
                Text(String(flow.step + 1) + "/" + String(flow.questions.count))
                    .font(theme.font(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
            } else {
                HStack(spacing: 5) {
                    ForEach(flow.questions.indices, id: \.self) { index in
                        if index == flow.step {
                            Circle().strokeBorder(theme.accent, lineWidth: 1.5).frame(width: 8, height: 8)
                                .overlay(Circle().fill(theme.accent).frame(width: 3, height: 3))
                        } else if flow.answered(index) {
                            Circle().fill(theme.text).frame(width: 6, height: 6)
                        } else {
                            Circle().strokeBorder(theme.strongBorder, lineWidth: 1).frame(width: 6, height: 6)
                        }
                    }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Question " + String(flow.step + 1) + " of " + String(flow.questions.count))
    }
}

/// Lettered options, each with its whole label and up to three lines of
/// detail below it. A list taller than `maxScrollHeight` scrolls, with the
/// hidden count at each edge.
public struct DockOptionList: View {
    @Environment(\.conversationTheme) private var theme
    let flow: InteractionFlow
    let choose: (Int) -> Void
    @State private var hovered: Int?
    /// The scrolled-to part of the options.
    @State private var visible = CGRect.zero
    @State private var opened = false
    /// Each row's vertical extent within the scrolled content.
    @State private var frames: [Int: ClosedRange<CGFloat>] = [:]

    public static let minimumRowHeight: CGFloat = 32
    public static let spacing: CGFloat = 2
    /// The tallest a scrolling list grows before it scrolls.
    public static let maxScrollHeight: CGFloat = 280
    /// Detail lines a row shows; the rest is in its tooltip.
    public static let detailLines = 3
    private nonisolated static let space = "dock.options"

    /// The current question's options; clicking one calls `choose` with it.
    public init(flow: InteractionFlow, choose: @escaping (Int) -> Void) {
        self.flow = flow
        self.choose = choose
    }

    /// Options hidden above and below a list scrolled this far: those whose
    /// middle is outside the viewport.
    public static func hidden(frames: [ClosedRange<CGFloat>], offset: CGFloat, viewport: CGFloat) -> (above: Int, below: Int) {
        guard viewport > 0 else { return (0, 0) }
        let middles = frames.map { ($0.lowerBound + $0.upperBound) / 2 }
        return (middles.filter { $0 < offset }.count, middles.filter { $0 > offset + viewport }.count)
    }

    /// A–Z, then AA, AB, and so on, as in the TUI.
    public static func marker(_ index: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        var remaining = index, marker = ""
        repeat {
            marker = String(letters[remaining % 26]) + marker
            remaining = remaining / 26 - 1
        } while remaining >= 0
        return marker
    }

    /// The option a typed letter picks. Only single letters are keys, so
    /// options past Z are reached with the arrows.
    public static func index(forKey key: String, count: Int) -> Int? {
        guard key.count == 1, let scalar = key.lowercased().unicodeScalars.first,
              ("a"..."z").contains(scalar) else { return nil }
        let index = Int(scalar.value - UnicodeScalar("a").value)
        return index < count ? index : nil
    }

    public var body: some View {
        let options = flow.question.options
        let hidden = Self.hidden(frames: options.indices.compactMap { frames[$0] },
                                 offset: visible.minY, viewport: visible.height)
        VStack(spacing: Self.spacing) {
            if hidden.above > 0 { overflow(hidden.above, up: true) }
            ScrollViewReader { proxy in
                ScrollView {
                    rows
                }
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize)
                // As tall as the options, up to the limit.
                .frame(maxHeight: Self.maxScrollHeight)
                .fixedSize(horizontal: false, vertical: true)
                .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { _, rect in visible = rect }
                .onChange(of: flow.cursor) { _, cursor in proxy.scrollTo(cursor) }
                // Each question mounts its own list; one answered earlier
                // opens on its answer once the options are laid out.
                .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height > 0 } action: { _, laidOut in
                    guard laidOut, !opened else { return }
                    opened = true
                    proxy.scrollTo(flow.cursor)
                }
            }
            if hidden.below > 0 { overflow(hidden.below, up: false) }
        }
    }

    var rows: some View {
        VStack(spacing: Self.spacing) {
            ForEach(Array(flow.question.options.enumerated()), id: \.offset) { index, option in
                DockOptionRow(flow: flow, index: index, option: option, hovered: hovered == index,
                              hover: { hovered = $0 ? index : (hovered == index ? nil : hovered) }, choose: choose)
                    .onGeometryChange(for: ClosedRange<CGFloat>.self) { proxy in
                        let frame = proxy.frame(in: .named(Self.space))
                        return frame.minY...max(frame.minY, frame.maxY)
                    } action: { frames[index] = $0 }
                    .id(index)
            }
        }
        .coordinateSpace(.named(Self.space))
    }

    private func overflow(_ count: Int, up: Bool) -> some View {
        HStack(spacing: 6) {
            ConversationIconView(up ? .caretUp : .caretDown, size: 10)
            Text(String(count) + " more").font(theme.font(size: 11))
        }
        .foregroundStyle(theme.muted)
        // Under the labels.
        .padding(.leading, DockOptionRow.padding.leading + DockOptionRow.markerWidth + DockOptionRow.spacing)
        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
    }
}

/// One lettered option. The letter and checkbox sit on the label's first
/// line, and the label is never cut short. The highlight is a fill, so moving
/// it never rewraps a row.
public struct DockOptionRow: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.conversationTheme) private var theme
    let flow: InteractionFlow
    let index: Int
    let option: String
    var hovered = false
    var hover: (Bool) -> Void = { _ in }
    let choose: (Int) -> Void

    public static let padding = EdgeInsets(top: 7, leading: 8, bottom: 7, trailing: 8)
    public static let markerWidth: CGFloat = 18
    public static let spacing: CGFloat = 10
    /// Between the label and its detail.
    public static let detailSpacing: CGFloat = 2

    /// The option at `index` of the current question, which is `option`.
    public init(flow: InteractionFlow, index: Int, option: String, hovered: Bool = false,
                hover: @escaping (Bool) -> Void = { _ in }, choose: @escaping (Int) -> Void) {
        self.flow = flow
        self.index = index
        self.option = option
        self.hovered = hovered
        self.hover = hover
        self.choose = choose
    }

    public var body: some View {
        let highlighted = index == flow.cursor
        let checked = flow.mode == .multiple && flow.answers[flow.step].choices.contains(option)
        let selected = flow.mode == .multiple ? checked : highlighted
        let detail = flow.question.optionDetails[option] ?? ""
        HStack(alignment: .top, spacing: Self.spacing) {
            Text(DockOptionList.marker(index))
                .font(theme.font(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.muted)
                .lineLimit(1).minimumScaleFactor(0.65)
                .frame(width: Self.markerWidth, height: Self.markerWidth)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.text.opacity(0.15)))
            if flow.mode == .multiple {
                DockCheckbox(checked: checked).padding(.top, 2)
            }
            VStack(alignment: .leading, spacing: Self.detailSpacing) {
                Text(flow.question.optionLabels[option] ?? option)
                    .font(theme.font(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 18)
                if !detail.isEmpty { DockOptionDetail(text: detail).frame(minHeight: 16) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Self.padding)
        .frame(minHeight: DockOptionList.minimumRowHeight)
        .background(highlighted ? theme.text.opacity(0.06) : hovered ? theme.hover : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            if highlighted && contrast == .increased {
                RoundedRectangle(cornerRadius: 6).strokeBorder(theme.text)
            }
        }
        .contentShape(Rectangle())
        .onHover(perform: hover)
        .onTapGesture { if !flow.submitting { choose(index) } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { if !flow.submitting { choose(index) } }
    }
}

/// An option's detail, up to `DockOptionList.detailLines` lines. Detail cut
/// short is in full in its tooltip.
private struct DockOptionDetail: View {
    @Environment(\.conversationTheme) private var theme
    let text: String
    @State private var shown: CGFloat = 0
    @State private var full: CGFloat = 0

    var body: some View {
        let detail = Text(text).font(theme.font(size: 12))
        detail.foregroundStyle(theme.muted)
            .lineLimit(DockOptionList.detailLines).truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            // The column's width, for the measurement and the tooltip's target.
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shown = $0 }
            // The whole detail at this width, measured to tell if it's cut.
            .background(alignment: .top) {
                detail.fixedSize(horizontal: false, vertical: true).hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { full = $0 }
            }
            .help(full > shown + 0.5 ? text : "")
            // The row already reads the whole detail.
            .accessibilityHint("")
    }
}

/// A multiple choice's checkbox.
public struct DockCheckbox: View {
    let checked: Bool
    public static let size = MicaChoiceMark.size

    public init(checked: Bool) { self.checked = checked }

    public var body: some View {
        MicaChoiceMark(multiple: true, selected: checked)
    }
}
#endif
