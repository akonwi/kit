import SwiftUI

/// One batch of tool calls. By default a lone call is just its row; a group
/// of consecutive calls has a disclosure header above a row per call, open
/// through ``ToolBatchDisclosure/collapseThreshold`` calls unless the person
/// chose otherwise. An app with its own rule passes the disclosure. A row
/// that opens shows the app's detail beneath it.
///
/// The app keeps the state and supplies what only it knows: what each
/// chip opens, the detail of an opened row, and anything it draws above a
/// row, such as the model's thinking.
public struct ToolCallBatch<Preface: View, Detail: View>: View {
    @Environment(\.conversationTheme) private var theme
    let rows: [ToolCallRowModel]
    @Binding var expanded: Bool?
    @Binding var selected: String?
    let live: Bool
    let disclosure: ToolBatchDisclosure?
    let titleWidth: CGFloat?
    let onExpand: () -> Void
    let link: (ToolCallRowModel) -> ToolCallChipLink?
    let stop: (ToolCallRowModel) -> ToolCallChipLink?
    let preface: (ToolCallRowModel) -> Preface
    let detail: (ToolCallRowModel) -> Detail

    /// - Parameters:
    ///   - expanded: The person's choice to open or close a group, or nil
    ///     to follow the default.
    ///   - selected: The ID of the row whose detail is open.
    ///   - live: Whether the batch is running, so a closed group shows a
    ///     spinner.
    ///   - disclosure: How the batch presents, or nil for the default by
    ///     its size and `expanded`. Its header toggles `expanded`.
    ///   - titleWidth: The width of a title column the rows share, or nil
    ///     for each title's own width.
    ///   - onExpand: Called when the person opens a group.
    ///   - link: What a row's chip opens, or nil when it opens nothing.
    ///   - stop: What stops a row's running work, such as a background
    ///     task, or nil when nothing does.
    ///   - preface: What the app draws above a row.
    ///   - detail: What an opened row shows beneath itself.
    public init(rows: [ToolCallRowModel], expanded: Binding<Bool?>, selected: Binding<String?>, live: Bool = false,
                disclosure: ToolBatchDisclosure? = nil,
                titleWidth: CGFloat? = nil, onExpand: @escaping () -> Void = {},
                link: @escaping (ToolCallRowModel) -> ToolCallChipLink? = { _ in nil },
                stop: @escaping (ToolCallRowModel) -> ToolCallChipLink? = { _ in nil },
                @ViewBuilder preface: @escaping (ToolCallRowModel) -> Preface,
                @ViewBuilder detail: @escaping (ToolCallRowModel) -> Detail) {
        self.rows = rows
        self._expanded = expanded
        self._selected = selected
        self.live = live
        self.disclosure = disclosure
        self.titleWidth = titleWidth
        self.onExpand = onExpand
        self.link = link
        self.stop = stop
        self.preface = preface
        self.detail = detail
    }

    public var body: some View {
        let disclosure = disclosure ?? ToolBatchDisclosure(count: rows.count, expanded: expanded)
        VStack(alignment: .leading, spacing: 2) {
            if case .group(let open) = disclosure { header(open: open) }
            if disclosure.showsRows {
                ForEach(rows) { row in
                    preface(row)
                    ToolCallRow(row: row, titleWidth: titleWidth, open: selected == row.id, link: link(row),
                                stop: row.status == .running ? stop(row) : nil,
                                toggle: { toggle(row.id) }) { detail(row) }
                }
            }
        }
        #if os(macOS)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        #endif
    }

    private func toggleGroup(open: Bool) {
        #if os(macOS)
        expanded = !open
        if !open { onExpand() }
        #else
        withAnimation(.snappy) { expanded = !open }
        if !open { onExpand() }
        #endif
    }

    private func toggle(_ id: String) {
        #if os(macOS)
        selected = selected == id ? nil : id
        #else
        withAnimation(.snappy) { selected = selected == id ? nil : id }
        #endif
    }

    private var failures: Int { rows.filter(\.failed).count }

    /// "1 tool call" or "N tool calls".
    private var count: String { rows.count == 1 ? "1 tool call" : "\(rows.count) tool calls" }

    @ViewBuilder private func header(open: Bool) -> some View {
        #if os(macOS)
        Button { toggleGroup(open: open) } label: {
            HStack(spacing: 10) {
                Group {
                    if live && !open {
                        KitSpinner().foregroundStyle(theme.accent)
                    } else {
                        ConversationIconView(open ? .caretDown : .caretRight, size: 10)
                    }
                }.frame(width: 16)
                Text(count)
                if failures > 0 {
                    Text("·")
                    Text("\(failures) failed").foregroundStyle(theme.danger)
                }
            }
            .font(theme.font(size: 12))
            .padding(.horizontal, 8).frame(height: 24).contentShape(Rectangle())
        }
        .buttonStyle(HoverFillStyle()).foregroundStyle(theme.muted)
        .accessibilityLabel("\(open ? "Collapse" : "Expand") \(rows.count) recorded tool \(rows.count == 1 ? "call" : "calls")")
        #else
        Button { toggleGroup(open: open) } label: {
            HStack(spacing: 8) {
                Group {
                    if live && !open {
                        KitSpinner().foregroundStyle(theme.accent)
                    } else {
                        ConversationIconView(open ? .caretDown : .caretRight, size: 12)
                    }
                }
                .frame(width: 16)
                Text(count)
                if failures > 0 {
                    Text("· \(failures) failed").foregroundStyle(theme.danger)
                }
            }
            .font(theme.font(size: 15))
            .foregroundStyle(theme.muted)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        #endif
    }
}

extension ToolCallBatch where Preface == EmptyView {
    /// A batch with nothing drawn above its rows.
    public init(rows: [ToolCallRowModel], expanded: Binding<Bool?>, selected: Binding<String?>, live: Bool = false,
                disclosure: ToolBatchDisclosure? = nil,
                titleWidth: CGFloat? = nil, onExpand: @escaping () -> Void = {},
                link: @escaping (ToolCallRowModel) -> ToolCallChipLink? = { _ in nil },
                stop: @escaping (ToolCallRowModel) -> ToolCallChipLink? = { _ in nil },
                @ViewBuilder detail: @escaping (ToolCallRowModel) -> Detail) {
        self.init(rows: rows, expanded: expanded, selected: selected, live: live, disclosure: disclosure, titleWidth: titleWidth,
                  onExpand: onExpand, link: link, stop: stop, preface: { _ in EmptyView() }, detail: detail)
    }
}

/// A tool call's row: status icon, title, chip, facts, and on the Mac a
/// chevron when it has a detail. An open row shows the detail beneath it.
private struct ToolCallRow<Detail: View>: View {
    @Environment(\.conversationTheme) private var theme
    let row: ToolCallRowModel
    let titleWidth: CGFloat?
    let open: Bool
    let link: ToolCallChipLink?
    let stop: ToolCallChipLink?
    let toggle: () -> Void
    @ViewBuilder let detail: () -> Detail
    #if os(macOS)
    @State private var hovering = false
    #endif

    private var shown: Bool { open && row.expandable }
    private var notRun: Bool { row.status == .notRun }

    private var titleColor: Color {
        if let tone = row.titleTone { return color(tone) }
        return notRun ? theme.muted : theme.text
    }

    /// The muted text after the chip, as a background task's command.
    @ViewBuilder private func note(size: CGFloat) -> some View {
        if let note = row.note {
            Text(note)
                .font(theme.font(size: size, design: .monospaced))
                .foregroundStyle(theme.muted).lineLimit(1).truncationMode(.tail)
        }
    }

    private func color(_ tone: ToolCallRowModel.Fact.Tone) -> Color {
        switch tone {
        case .muted: theme.muted
        case .text: theme.text
        case .success: theme.success
        case .danger: theme.danger
        }
    }

    #if os(macOS)
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            line.padding(.horizontal, 8)
            if shown {
                Rectangle().fill(theme.border).frame(height: 1)
                detail()
            }
        }
        .background {
            if shown {
                RoundedRectangle(cornerRadius: 4).fill(theme.raised)
            } else if hovering && row.expandable {
                RoundedRectangle(cornerRadius: 4).fill(theme.hover)
            }
        }
        .overlay {
            if shown { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private var line: some View {
        HStack(spacing: 10) {
            icon(size: 14).frame(width: 16)
            Text(row.title)
                .font(theme.font(size: 13)).lineLimit(1)
                .foregroundStyle(titleColor)
                .frame(width: titleWidth, alignment: .leading)
            ToolRowDetails(spacing: 10) {
                if let chip = row.chip {
                    HStack(spacing: 8) {
                        MacToolChip(chip: chip, muted: notRun, fill: shown ? frameHover : frame, link: link)
                        note(size: 11)
                    }
                } else {
                    Color.clear.frame(width: 0, height: 0)
                }
                HStack(spacing: 10) {
                    facts(size: 11)
                    if let stop, hovering || shown { MacStopButton(stop: stop) }
                }
            }
            if row.expandable {
                ConversationIconView(shown ? .caretDown : .caretRight, size: 10)
                    .foregroundStyle(shown ? theme.text : theme.muted)
                    .frame(width: 10)
            } else {
                Color.clear.frame(width: 10, height: 1)
            }
        }
        .frame(height: 28)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if row.expandable { toggle() } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(row.expandable ? .isButton : [])
        .accessibilityValue(row.expandable ? (shown ? "Expanded" : "Collapsed") : "")
        .accessibilityAction { if row.expandable { toggle() } }
    }

    /// The fill behind a chip, and behind one in an open row.
    private var frame: Color { theme.raised.mix(with: theme.hover, by: 0.7) }
    private var frameHover: Color { theme.hover.mix(with: theme.border, by: 0.3) }

    private var accessibilityLabel: String {
        var parts = [row.title]
        if let chip = row.chip { parts.append(chip.text) }
        parts += row.facts.map(\.text)
        if notRun { parts.append("not run") }
        else if row.failed { parts.append("failed") }
        else if row.status == .running { parts.append("running") }
        return parts.joined(separator: ", ")
    }

    private func duration(_ interval: TimeInterval) -> some View {
        Text(ToolCallRowModel.Timing.format(interval))
            .font(theme.font(size: 11, design: .monospaced)).foregroundStyle(theme.muted).fixedSize()
    }
    #else
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                icon(size: 16).frame(width: 16)
                Text(row.title)
                    .font(theme.font(size: 15))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .layoutPriority(1)
                // The chip and the facts share one line that never outgrows the row.
                ToolRowDetails(spacing: 8) {
                    if let chip = row.chip {
                        HStack(spacing: 6) {
                            if let link {
                                linkChip(chip.text, link: link)
                            } else {
                                chipText(chip.text, color: theme.text, truncation: chip.cutsHead ? .head : .tail).chipBox(theme)
                            }
                            note(size: 12)
                        }
                    } else {
                        Color.clear.frame(width: 0, height: 0)
                    }
                    HStack(spacing: 6) {
                        facts(size: 12)
                        if let stop {
                            Button { stop.open() } label: {
                                HStack(spacing: 3) {
                                    ConversationIconView(.stop, size: 10)
                                    Text("Stop").font(theme.font(size: 12))
                                }
                                .foregroundStyle(theme.danger)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(stop.label)
                            .accessibilityIdentifier(stop.identifier ?? "")
                        }
                    }
                }
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
            .onTapGesture { if row.expandable { toggle() } }
            // A row whose chip opens something keeps the link its own element.
            .accessibilityElement(children: link == nil ? .combine : .contain)
            .accessibilityAddTraits(row.expandable ? .isButton : [])
            if shown {
                detail()
                    .padding(.leading, 24)
                    .padding(.bottom, 6)
            }
        }
    }

    /// A chip that opens what it names, with a chevron.
    private func linkChip(_ text: String, link: ToolCallChipLink) -> some View {
        Button { link.open() } label: {
            HStack(spacing: 4) {
                chipText(text, color: theme.accent, truncation: .tail)
                ConversationIconView(.caretRight, size: 10)
                    .foregroundStyle(theme.strongBorder)
            }
            .chipBox(theme)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(link.label)
        .accessibilityIdentifier(link.identifier ?? "")
    }

    private func chipText(_ text: String, color: Color, truncation: Text.TruncationMode) -> some View {
        Text(text)
            .font(theme.font(size: 12, design: .monospaced))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(truncation)
    }
    #endif

    @ViewBuilder private func icon(size: CGFloat) -> some View {
        switch row.status {
        case .running: KitSpinner().foregroundStyle(theme.accent)
        case .notRun: ConversationIconView(.prohibit, size: size).foregroundStyle(theme.muted)
        // A failed call says so; an unrun one shows "Not run" beside it.
        case .failed: ConversationIconView(.warningCircle, size: size, label: "Failed").foregroundStyle(theme.danger)
        case .finished: ConversationIconView(row.icon, size: size).foregroundStyle(row.icon == .check ? theme.success : theme.muted)
        case .timedOut: ConversationIconView(.timer, size: size, label: "Timed out").foregroundStyle(theme.danger)
        case .stopped: ConversationIconView(.prohibit, size: size, label: "Stopped").foregroundStyle(theme.warning)
        }
    }

    @ViewBuilder private func facts(size: CGFloat) -> some View {
        if notRun {
            Text("Not run").font(theme.font(size: size)).foregroundStyle(theme.muted)
        } else {
            ForEach(Array(row.facts.enumerated()), id: \.offset) { _, fact in
                // Counts and codes are short; prose, such as an answer, is cut.
                Text(fact.text)
                    .font(theme.font(size: size, design: fact.monospaced ? .monospaced : .default))
                    .foregroundStyle(color(fact.tone)).lineLimit(1).truncationMode(.tail)
                    .fixedSize(horizontal: fact.monospaced, vertical: false)
            }
            if let timing = row.timing, timing.clock, row.status == .running {
                TimelineView(.periodic(from: timing.started, by: 1)) { timeline in
                    Text(ToolCallRowModel.Timing.clock(timeline.date.timeIntervalSince(timing.started)))
                        .font(theme.font(size: size, design: .monospaced)).foregroundStyle(theme.muted).fixedSize()
                }
            }
            #if os(macOS)
            if let timing = row.timing, !timing.clock {
                if row.status == .running {
                    TimelineView(.periodic(from: timing.started, by: 1)) { timeline in
                        duration(timeline.date.timeIntervalSince(timing.started))
                    }
                } else if let finished = timing.finished {
                    duration(finished.timeIntervalSince(timing.started))
                }
            }
            #endif
        }
    }
}

#if os(macOS)
/// A tool call's arguments in a mono chip. A chip that opens something
/// carries ↗, takes the link pointer, and turns the accent color under it.
private struct MacToolChip: View {
    @Environment(\.conversationTheme) private var theme
    let chip: ToolCallRowModel.Chip
    let muted: Bool
    let fill: Color
    let link: ToolCallChipLink?
    @State private var hovering = false

    var body: some View {
        if let link {
            Button { link.open() } label: { label }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .pointerStyle(.link)
                .help(link.label)
        } else {
            label
        }
    }

    private var label: some View {
        let linked = link != nil
        let tint = linked && hovering ? theme.accent : (muted ? theme.muted : theme.text)
        return HStack(spacing: 5) {
            Text(chip.text)
                .font(theme.font(size: 11, design: .monospaced))
                .lineLimit(1).truncationMode(chip.cutsHead ? .head : .tail)
            if linked {
                ConversationIconView(.arrowUpRight, size: 10)
                    .foregroundStyle(hovering ? theme.accent : theme.muted)
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(linked && hovering ? fill.mix(with: theme.border, by: 0.35) : fill,
                    in: RoundedRectangle(cornerRadius: 3))
        .contentShape(RoundedRectangle(cornerRadius: 3))
    }
}

/// Stop beside a running row's time: a square and the word, as the Log
/// tab's header has it.
private struct MacStopButton: View {
    @Environment(\.conversationTheme) private var theme
    let stop: ToolCallChipLink

    var body: some View {
        Button { stop.open() } label: {
            HStack(spacing: 4) {
                ConversationIconView(.stop, size: 10)
                Text("Stop").font(theme.font(size: 11))
            }
            .padding(.horizontal, 6).padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverFillStyle())
        .foregroundStyle(theme.text)
        .help(stop.label)
        .accessibilityLabel(stop.label)
        .accessibilityIdentifier(stop.identifier ?? "")
    }
}

/// A plain button whose label sits on the hover fill under the pointer or
/// while pressed, as the Mac's transcript disclosures are drawn.
private struct HoverFillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Tracked(configuration: configuration)
    }

    private struct Tracked: View {
        @Environment(\.conversationTheme) private var theme
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        let configuration: Configuration

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(enabled && (hovering || configuration.isPressed) ? theme.hover : .clear)
                }
                .onHover { hovering = $0 }
        }
    }
}
#else
private extension View {
    /// A chip's box: the raised fill inside a hairline.
    func chipBox(_ theme: ConversationTheme) -> some View {
        padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(theme.raised, in: RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border, lineWidth: 0.5) }
    }
}
#endif
