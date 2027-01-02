import KitFigures
import SwiftUI

/// The sizes figures are drawn at.
enum FigureType {
    /// A row's label and value.
    static let label: CGFloat = 14
    /// Notes, bodies, dates and headings.
    static let note: CGFloat = 13
    /// A task's, step's or event's title: a point over the labels on iOS,
    /// and never larger than the Mac's 14-point body text.
    #if os(macOS)
    static let title: CGFloat = 14
    #else
    static let title: CGFloat = 15
    #endif
    /// The space either side of a figure in its card.
    static let inset: CGFloat = 14
    /// The widest a timeline's dates are drawn.
    #if os(macOS)
    static let maxLane: CGFloat = 128
    #else
    static let maxLane: CGFloat = 88
    #endif
    /// A step's number.
    static let badge: CGFloat = 11
    /// A stat value too long to draw large, and a stat's label.
    static let statDetail: CGFloat = 12
    /// A single meter's value.
    static let meter: CGFloat = 15
    /// A stat's value.
    static let statLarge: CGFloat = 26
}

extension ConversationTheme {
    /// A value in a figure: monospaced, so digits line up down a column.
    @MainActor fileprivate func figureValue(weight: Font.Weight = .regular) -> Font {
        font(size: FigureType.label, weight: weight, design: .monospaced)
    }

    /// The unfilled part of a track.
    fileprivate var figureTrack: Color { text.opacity(0.09) }
    /// A bar beside a highlighted one.
    fileprivate var figureQuiet: Color { text.opacity(0.32) }
}

extension View {
    /// The full text of a label that can be cut: a tooltip on the Mac, and
    /// what VoiceOver reads on both.
    func figureHelp(_ text: String) -> some View {
        #if os(macOS)
        help(text).accessibilityLabel(text)
        #else
        accessibilityLabel(text)
        #endif
    }

    /// What VoiceOver reads instead of what's drawn. On a `Text` itself,
    /// `accessibilityLabel` picks the overload that returns a `Text`, and the
    /// Mac still reads the drawn characters.
    fileprivate func figureSpoken(_ text: String) -> some View { accessibilityLabel(text) }

    /// The space around a figure in its card.
    public func figureInsets() -> some View {
        padding(.horizontal, FigureType.inset).padding(.top, 8).padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Columns of one width across the space offered. Its ideal width gives every
/// column the widest one's, so where it fits nothing in it is cut.
private struct EqualColumns: Layout {
    var spacing: CGFloat = 0

    private func column(_ width: CGFloat, _ count: Int) -> CGFloat {
        max(0, (width - spacing * CGFloat(count - 1)) / CGFloat(max(count, 1)))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let ideal = widest * CGFloat(subviews.count) + spacing * CGFloat(subviews.count - 1)
        let width = proposal.width.map { $0.isFinite ? $0 : ideal } ?? ideal
        let offer = ProposedViewSize(width: column(width, subviews.count), height: nil)
        return CGSize(width: width, height: subviews.map { $0.sizeThatFits(offer).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = column(bounds.width, subviews.count)
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: bounds.minX + (width + spacing) * CGFloat(index), y: bounds.minY),
                          proposal: ProposedViewSize(width: width, height: nil))
        }
    }
}

/// A figure's body, drawn for its kind (ADR 0054). An app puts it in a
/// `MarkdownFence` named by `title(of:)`, inside `figureInsets()`.
public struct FigureView: View {
    let figure: Figure

    public init(figure: Figure) {
        self.figure = figure
    }

    /// What a figure's card is called: its title, or else its kind.
    public static func title(of figure: Figure) -> String {
        figure.title.isEmpty ? figure.kind.rawValue.capitalized : figure.title
    }

    public var body: some View {
        switch figure.kind {
        case .stat: StatFigure(items: figure.items)
        case .bars: BarsFigure(items: figure.items)
        case .meter: MeterFigure(items: figure.items)
        case .timeline: ListingFigure(items: figure.items, marker: TimelineMarker.init, lane: true)
        case .steps: ListingFigure(items: figure.items, marker: StepMarker.init, lane: false)
        case .checklist: ChecklistFigure(items: figure.items)
        case .decision: DecisionFigure(figure: figure)
        case .delta: DeltaFigure(figure: figure)
        case .spec: SpecFigure(items: figure.items)
        case .tree: TreeFigure(items: figure.items)
        case .compare: CompareFigure(figure: figure)
        case .score: ScoreFigure(items: figure.items)
        case .stack: StackFigure(figure: figure)
        }
    }
}

/// Large numbers in columns across the card, each over its label, falling to
/// two columns and then one when the card is narrow. A value drawn large
/// never shrinks or truncates; one too long for that is set at the label's
/// size and wraps.
private struct StatFigure: View {
    let items: [Figure.Item]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            rows(of: max(items.count, 1))
            rows(of: 2)
            rows(of: 1)
        }
    }

    private func rows(of count: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(stride(from: 0, to: items.count, by: count)), id: \.self) { start in
                EqualColumns(spacing: 16) {
                    ForEach(start..<start + count, id: \.self) { index in
                        // A short last row keeps the columns above it.
                        if index < items.count { StatColumn(item: items[index]) } else { Color.clear.frame(width: 0, height: 0) }
                    }
                }
            }
        }
    }
}

private struct StatColumn: View {
    @Environment(\.conversationTheme) private var theme
    let item: Figure.Item

    private var large: Font { theme.font(size: FigureType.statLarge, weight: .semibold) }

    private var color: Color { item.accent ? theme.accent : item.muted ? theme.muted : theme.text }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if item.small {
                // Too long to draw large: set at the label's size on the
                // large values' baseline, so the labels still line up.
                ZStack(alignment: Alignment(horizontal: .leading, vertical: .lastTextBaseline)) {
                    Text(verbatim: "0").font(large).hidden()
                    Text(item.value).font(theme.font(size: FigureType.statDetail, weight: .medium)).monospacedDigit().foregroundStyle(color)
                }
            } else {
                Text(item.value).font(large).monospacedDigit().tracking(-0.5).foregroundStyle(color).fixedSize()
            }
            Text(item.label).font(theme.font(size: FigureType.statDetail)).foregroundStyle(theme.muted)
            if !item.spark.isEmpty {
                Sparkline(points: item.spark)
            }
            if !item.note.isEmpty {
                Text(item.note).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted)
            }
        }
        // Each number with its own label, not every number first.
        .accessibilityElement(children: .combine)
    }
}

/// A stat's sparkline: a muted line over a soft fill, its last point
/// in the accent.
private struct Sparkline: View {
    @Environment(\.conversationTheme) private var theme
    let points: [Int]
    static let height: CGFloat = 28

    private func location(_ index: Int, in size: CGSize) -> CGPoint {
        let step = points.count > 1 ? (size.width - 4) / CGFloat(points.count - 1) : 0
        let y = size.height - 2 - CGFloat(points[index]) / 1000 * (size.height - 4)
        return CGPoint(x: 2 + step * CGFloat(index), y: y)
    }

    var body: some View {
        Canvas { context, size in
            guard points.count > 1 else { return }
            var line = Path()
            line.move(to: location(0, in: size))
            for index in points.indices.dropFirst() { line.addLine(to: location(index, in: size)) }
            var area = line
            area.addLine(to: CGPoint(x: location(points.count - 1, in: size).x, y: size.height))
            area.addLine(to: CGPoint(x: location(0, in: size).x, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(theme.text.opacity(0.06)))
            context.stroke(line, with: .color(theme.muted), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            let last = location(points.count - 1, in: size)
            context.fill(Path(ellipseIn: CGRect(x: last.x - 2.5, y: last.y - 2.5, width: 5, height: 5)), with: .color(theme.accent))
        }
        .frame(width: min(120, max(90, CGFloat(points.count) * 8)), height: Self.height)
        .accessibilityHidden(true)
    }
}

/// A chart's rows: a label, what's drawn for the row, its value, and a muted
/// note, in lanes that line up. A long label is cut before the chart or its
/// numbers; in a card too narrow for that, the label and value sit over the
/// chart.
private struct ChartRows<Chart: View, Value: View>: View {
    @Environment(\.conversationTheme) private var theme
    let items: [Figure.Item]
    /// Whether the chart is one size and sits at the trailing edge, rather
    /// than taking the room the lanes leave.
    var trailing = false
    @ViewBuilder let chart: (Figure.Item) -> Chart
    @ViewBuilder let value: (Figure.Item) -> Value

    private var notes: Bool { items.contains { !$0.note.isEmpty } }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    GridRow {
                        // At least as wide as on every other chart, so the
                        // charts in one reply start together.
                        // The grid shares room evenly, so this layout fits
                        // where the label could have a track's least width.
                        label(item)
                            .frame(minWidth: 78, idealWidth: 96, maxWidth: trailing ? .infinity : nil, minHeight: 20, alignment: .leading)
                        chart(item)
                        value(item).gridColumnAlignment(.trailing).fixedSize()
                        if notes { RowNote(item: item) }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 12) {
                            label(item)
                            Spacer(minLength: 0)
                            value(item).fixedSize()
                        }
                        chart(item)
                        if !item.note.isEmpty { RowNote(item: item) }
                    }
                }
            }
        }
    }

    private func label(_ item: Figure.Item) -> some View {
        Text(item.label).font(theme.font(size: FigureType.label))
            .foregroundStyle(item.muted ? theme.muted : theme.text)
            .lineLimit(1).truncationMode(.middle).figureHelp(item.label)
    }
}

/// The muted note a row ends with.
private struct RowNote: View {
    @Environment(\.conversationTheme) private var theme
    let item: Figure.Item

    var body: some View {
        Text(item.note).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted).lineLimit(1)
    }
}

/// One bar per row on a track, with its value and its share if it has one.
/// The bold row takes the accent; the others recede.
private struct BarsFigure: View {
    @Environment(\.conversationTheme) private var theme
    let items: [Figure.Item]

    private var emphasized: Bool { items.contains(where: \.accent) }
    /// The longest share, which every row leaves room for.
    private var share: String { items.map(\.share).max { $0.count < $1.count } ?? "" }

    var body: some View {
        ChartRows(items: items) { item in
            Track(scale: item.scale, fill: item.accent ? theme.accent : item.muted || emphasized ? theme.figureQuiet : theme.muted)
        } value: { item in
            HStack(spacing: 12) {
                Text(item.value).font(theme.figureValue(weight: .medium))
                    .foregroundStyle(item.muted ? theme.muted : theme.text)
                if !share.isEmpty {
                    Text(share).hidden().overlay(alignment: .trailing) { Text(item.share).fixedSize() }
                        .font(theme.figureValue()).foregroundStyle(theme.muted)
                }
            }
        }
    }
}

/// A 6 pt track filled scale thousandths of its width, with an optional
/// target tick a share of the way along. A value above zero always shows.
private struct Track: View {
    @Environment(\.conversationTheme) private var theme
    let scale: Int
    let fill: Color
    var tick: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(theme.figureTrack)
            if scale > 0 {
                Capsule().fill(fill).frame(width: max(6, geometry.size.width * CGFloat(scale) / 1000))
            }
            if let tick {
                // Past the track above and below, without making it taller.
                Rectangle().fill(theme.text.opacity(0.65)).frame(width: 1, height: 14)
                    .offset(x: geometry.size.width * tick - 0.5, y: -4)
            }
        }
        .frame(minWidth: 64, maxWidth: .infinity).frame(height: 6)
        .accessibilityHidden(true)
    }
}

/// A single meter's share as one track with its value, and the note under
/// it; or rows like bars, each against its own target, the targets' ticks
/// lined up four fifths along. A meter past its target turns warning.
private struct MeterFigure: View {
    @Environment(\.conversationTheme) private var theme
    let items: [Figure.Item]

    private var emphasized: Bool { items.contains(where: \.accent) }

    var body: some View {
        if let item = items.first, items.count == 1, item.target.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Track(scale: item.scale, fill: item.over ? theme.warning : theme.accent)
                    Text(item.value)
                        .font(theme.font(size: FigureType.meter, weight: .semibold, design: .monospaced))
                        .foregroundStyle(item.over ? theme.warning : theme.text).fixedSize()
                }
                if !item.note.isEmpty {
                    Text(item.note).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted)
                }
            }
        } else {
            ChartRows(items: items) { item in
                let quiet = item.muted || (emphasized && !item.accent)
                Track(scale: item.scale, fill: item.over ? theme.warning : quiet ? theme.figureQuiet : theme.accent, tick: 0.8)
            } value: { item in
                Text("\(item.value) / \(item.target)").font(theme.figureValue(weight: .medium))
                    .foregroundStyle(item.muted ? theme.muted : theme.text)
                    .figureSpoken("\(item.value) of \(item.target)\(item.over ? ", over target" : "")")
            }
        }
    }
}

/// A timeline item's marker in a 20 pt halo: filled when done or when
/// nothing is bold, the accent when now, hollow when still to come.
private struct TimelineMarker: View {
    @Environment(\.conversationTheme) private var theme
    let item: Figure.Item

    var body: some View {
        ZStack {
            Circle().fill(item.state == .now ? theme.accent.opacity(0.15) : theme.text.opacity(0.04))
            Group {
                switch item.state {
                case .now: Circle().fill(theme.accent)
                case .next: Circle().strokeBorder(theme.muted, lineWidth: 1).background(theme.surface, in: Circle())
                case .done, .open, .none: Circle().fill(theme.muted)
                }
            }
            .frame(width: 10, height: 10)
        }
        .frame(width: 20, height: 20)
        .accessibilityElement()
        .figureSpoken(item.state == .now ? "Now" : item.state == .next ? "Upcoming" : "")
        .accessibilityHidden(item.state != .now && item.state != .next)
    }
}

/// A step's marker: a check when done, and otherwise its number, on the
/// accent when it is the current step.
private struct StepMarker: View {
    @Environment(\.conversationTheme) private var theme
    let item: Figure.Item

    var body: some View {
        ZStack {
            switch item.state {
            case .done:
                Circle().fill(theme.muted)
                ConversationIconView(.check, size: 12, label: "Done").foregroundStyle(theme.surface)
            case .now:
                Circle().fill(theme.accent)
                number.foregroundStyle(theme.surface).figureSpoken("\(item.label), current step")
            case .next, .open, .none:
                Circle().fill(theme.figureTrack)
                number.foregroundStyle(theme.muted)
            }
        }
        .frame(width: 20, height: 20)
    }

    private var number: some View {
        Text(item.label).font(theme.font(size: FigureType.badge, weight: .semibold)).monospacedDigit()
    }
}

/// A title with its note and body under it, which wrap.
private struct ItemText: View {
    @Environment(\.conversationTheme) private var theme
    let item: Figure.Item
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.value).font(theme.font(size: FigureType.title, weight: item.accent ? .semibold : .regular)).foregroundStyle(color)
            ForEach([item.note, item.body].filter { !$0.isEmpty }, id: \.self) { text in
                Text(text).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A checklist's tasks, one per row with no rail. A done task recedes, and
/// the task in hand sits on an accent wash. A subtask is inset so its box
/// sits under its task's title.
private struct ChecklistFigure: View {
    @Environment(\.conversationTheme) private var theme
    let items: [Figure.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    MarkdownCheckbox(item.state == .done ? .done : item.state == .now ? .current : .open)
                        .markdownCheckboxAlignment(capHeight: theme.capHeight(size: FigureType.title))
                    ItemText(item: item, color: item.accent ? theme.accent : item.muted || item.state == .done ? theme.muted : theme.text)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(item.state == .now ? theme.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .padding(.leading, item.level == 2 ? 26 : 0)
            }
        }
    }
}

/// Timeline items or steps: an optional lane such as a date, a marker on a
/// rail that joins it to the next, then the title with its note and body.
private struct ListingFigure<Marker: View>: View {
    @Environment(\.conversationTheme) private var theme
    let items: [Figure.Item]
    let marker: (Figure.Item) -> Marker
    /// Whether each item's label is shown in a lane before its marker.
    let lane: Bool

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let last = index == items.count - 1
                GridRow {
                    if lane {
                        // A long date truncates rather than pushing the
                        // event out of the card; the lane is as wide as
                        // the widest date, up to the cap.
                        Text(item.label)
                            .font(theme.font(size: FigureType.note)).monospacedDigit().foregroundStyle(theme.muted)
                            .lineLimit(1).truncationMode(.tail).figureHelp(item.label)
                            .frame(minWidth: 60, maxWidth: FigureType.maxLane, minHeight: 20, alignment: .leading).fixedSize()
                    }
                    VStack(spacing: 0) {
                        marker(item)
                        if !last {
                            Rectangle().fill(theme.text.opacity(0.25)).frame(width: 1).frame(maxHeight: .infinity)
                        }
                    }
                    ItemText(item: item, color: item.accent ? theme.accent : item.muted ? theme.muted : theme.text)
                        .padding(.vertical, 1)
                        .padding(.bottom, last ? 0 : 14)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A decision: its status as a chip washed in the status's color opposite
/// its date, then each option with its marker and reason, then the closing
/// note under a rule.
private struct DecisionFigure: View {
    @Environment(\.conversationTheme) private var theme
    let figure: Figure

    private var statusColor: Color {
        switch figure.status {
        case "accepted": theme.success
        case "rejected": theme.danger
        case "superseded": theme.muted
        default: theme.text
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !figure.status.isEmpty || !figure.date.isEmpty {
                HStack(spacing: 8) {
                    if !figure.status.isEmpty {
                        Text(figure.status.prefix(1).uppercased() + figure.status.dropFirst())
                            .font(theme.font(size: FigureType.note, weight: .semibold)).foregroundStyle(statusColor)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(statusColor.opacity(0.10), in: Capsule())
                    }
                    Spacer(minLength: 0)
                    if !figure.date.isEmpty {
                        Text(Figure.cut(figure.date, 20)).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted).lineLimit(1)
                    }
                }
            }
            ForEach(Array(figure.items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    DecisionMarker(item: item).frame(width: 10, height: 10)
                        .markdownCheckboxAlignment(capHeight: theme.capHeight(size: FigureType.label))
                    Text(item.label)
                        .font(theme.font(size: FigureType.label, weight: item.accent ? .semibold : .regular))
                        .foregroundStyle(item.accent ? theme.accent : item.muted ? theme.muted : theme.text)
                        .lineLimit(1).truncationMode(.tail).figureHelp(item.label)
                        .layoutPriority(1)
                    if !item.note.isEmpty {
                        Text(item.note).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: 90, alignment: .leading)
                    }
                }
                .frame(minHeight: 20)
            }
            if !figure.note.isEmpty {
                Rectangle().fill(theme.border).frame(height: 1)
                Text(figure.note).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// An option's marker: the choice an accent dot, an option ruled out a
/// muted ×, and one considered a hollow ring.
private struct DecisionMarker: View {
    @Environment(\.conversationTheme) private var theme
    let item: Figure.Item

    var body: some View {
        if item.accent {
            Circle().fill(theme.accent).accessibilityElement().figureSpoken("Chosen")
        } else if item.muted {
            ConversationIconView(.x, size: 12, label: "Ruled out").foregroundStyle(theme.muted)
        } else {
            Circle().strokeBorder(theme.muted, lineWidth: 1).accessibilityElement().figureSpoken("Considered")
        }
    }
}

/// Labelled values: the labels in one muted column as wide as the widest,
/// the values wrapping beside them with notes muted under them. The bold
/// row's value takes the accent.
private struct SpecFigure: View {
    @Environment(\.conversationTheme) private var theme
    let items: [Figure.Item]
    /// The widest a label is drawn, in points.
    private static var maxLabel: CGFloat { 180 }

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 12) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                GridRow(alignment: .firstTextBaseline) {
                    Text(item.label).font(theme.font(size: FigureType.label)).foregroundStyle(theme.muted)
                        .lineLimit(1).truncationMode(.tail).figureHelp(item.label)
                        // As wide as the label, up to the cap, so the
                        // column fits the widest label.
                        .frame(minWidth: 88, maxWidth: Self.maxLabel, alignment: .leading).fixedSize()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.value)
                            .font(theme.font(size: FigureType.label, weight: item.accent ? .semibold : .regular))
                            .foregroundStyle(item.accent ? theme.accent : item.muted ? theme.muted : theme.text)
                        ForEach([item.note, item.body].filter { !$0.isEmpty }, id: \.self) { text in
                            Text(text).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A tree as outline views draw one: 22 pt rows with a 1 pt guide for each
/// level above a node, 16 pt apart, and notes at the trailing edge. Bold
/// nodes take the accent.
private struct TreeFigure: View {
    @Environment(\.conversationTheme) private var theme
    let items: [Figure.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 0) {
                    ForEach(1..<max(item.level, 1), id: \.self) { _ in
                        Rectangle().fill(theme.text.opacity(0.18)).frame(width: 1).padding(.leading, 4)
                            .frame(width: 16, alignment: .leading)
                    }
                    Text(Figure.cut(item.label))
                        .font(theme.figureValue(weight: item.accent ? .semibold : .regular))
                        .foregroundStyle(item.accent ? theme.accent : item.muted ? theme.muted : theme.text)
                        .lineLimit(1).figureHelp(item.label)
                        .accessibilityValue("Level \(item.level)")
                    Spacer(minLength: 16)
                    if !item.note.isEmpty { RowNote(item: item) }
                }
                .frame(height: 22)
            }
        }
    }
}

/// Options side by side: centred columns under their names, `yes` as a check
/// and `no` as a muted dash, with the pick's column on an accent wash. When
/// the options don't fit, the criteria stay at the left while they scroll.
private struct CompareFigure: View {
    @Environment(\.conversationTheme) private var theme
    @Environment(\.conversationChrome) private var chrome
    let figure: Figure

    // Every row is one line, so the criteria and the options line up.
    private static var headingHeight: CGFloat { 30 }
    private static var rowHeight: CGFloat { 32 }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            EqualColumns {
                criteria
                options
            }
            HStack(alignment: .top, spacing: 0) {
                criteria.fixedSize()
                EqualColumns { options }
            }
            HStack(alignment: .top, spacing: 0) {
                criteria.frame(maxWidth: 140, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                // The options scroll out at the card's edge, not its inset.
                chrome.scrollHorizontally(HStack(alignment: .top, spacing: 0) { options }.fixedSize()
                    .padding(.trailing, FigureType.inset))
                    .padding(.trailing, -FigureType.inset)
            }
        }
    }

    private var criteria: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(width: 0, height: Self.headingHeight)
            ForEach(Array(figure.items.enumerated()), id: \.offset) { _, item in
                Text(Figure.cut(item.label)).font(theme.font(size: FigureType.label)).foregroundStyle(theme.text)
                    .lineLimit(1).figureHelp(item.label)
                    .frame(height: Self.rowHeight)
            }
        }
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var options: some View {
        ForEach(Array(figure.headings.enumerated()), id: \.offset) { column, heading in
            let picked = column == figure.pick
            VStack(spacing: 0) {
                Text(Figure.cut(heading)).font(theme.font(size: FigureType.label, weight: .semibold))
                    .foregroundStyle(picked ? theme.accent : theme.text)
                    .figureSpoken(picked ? "\(heading), highlighted" : heading)
                    .frame(height: Self.headingHeight)
                ForEach(Array(figure.items.enumerated()), id: \.offset) { _, item in
                    cell(column < item.cells.count ? item.cells[column] : "").frame(height: Self.rowHeight)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)
            .background(picked ? theme.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder private func cell(_ text: String) -> some View {
        switch text {
        case "yes": ConversationIconView(.check, size: 15, label: "Yes").foregroundStyle(theme.success)
        case "no": Text("–").font(theme.font(size: FigureType.label)).foregroundStyle(theme.muted).figureSpoken("No")
        default: Text(Figure.cut(text)).font(theme.font(size: FigureType.label)).monospacedDigit().foregroundStyle(theme.text)
        }
    }
}

/// Changes at the trailing edge: a sign lane and the value, with the total
/// under a rule; or values before (muted) and after, under muted headings,
/// with the change in success or danger when the figure says which way is
/// better.
private struct DeltaFigure: View {
    @Environment(\.conversationTheme) private var theme
    let figure: Figure

    private var paired: Bool { figure.items.contains { !$0.from.isEmpty } }
    private var signs: Bool { figure.items.contains { !$0.sign.isEmpty } }
    private var changes: Bool { figure.items.contains { !$0.change.isEmpty } }

    private func trendColor(_ item: Figure.Item, otherwise: Color) -> Color {
        switch item.trend {
        case .better: theme.success
        case .worse: theme.danger
        case .none: otherwise
        }
    }

    private func trendLabel(_ item: Figure.Item, _ text: String) -> String {
        switch item.trend {
        case .better: "\(text), better"
        case .worse: "\(text), worse"
        case .none: text
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted).gridColumnAlignment(.trailing)
    }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 12) {
            if figure.headings.count == 2 {
                GridRow {
                    Color.clear.frame(width: 0, height: 0)
                    heading(figure.headings[0])
                    Color.clear.frame(width: 0, height: 0)
                    heading(figure.headings[1])
                }
            }
            ForEach(Array(figure.items.enumerated()), id: \.offset) { _, item in
                let base = item.muted ? theme.muted : theme.text
                let weight: Font.Weight = item.accent ? .semibold : .regular
                if item.accent && figure.items.count > 1 {
                    Rectangle().fill(theme.border).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                }
                GridRow(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.label).font(theme.font(size: FigureType.label, weight: weight)).foregroundStyle(base)
                            .lineLimit(1).truncationMode(.middle).figureHelp(item.label)
                        if !item.note.isEmpty { RowNote(item: item) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if paired {
                        Text(item.from).font(theme.figureValue()).foregroundStyle(theme.muted)
                            .gridColumnAlignment(.trailing).fixedSize()
                        ConversationIconView(.arrowRight, size: 13, label: "to").foregroundStyle(theme.muted)
                    } else if signs {
                        Text(item.sign).font(theme.figureValue(weight: weight))
                            .foregroundStyle(trendColor(item, otherwise: base))
                            .gridColumnAlignment(.center).fixedSize()
                    }
                    Text(item.value).font(theme.figureValue(weight: weight))
                        .foregroundStyle(item.accent ? theme.accent : paired ? base : trendColor(item, otherwise: base))
                        .gridColumnAlignment(.trailing).fixedSize()
                        .figureSpoken(paired ? item.value : trendLabel(item, item.value))
                    if changes {
                        Text(item.change).font(theme.figureValue(weight: .medium))
                            .foregroundStyle(trendColor(item, otherwise: base))
                            .frame(minWidth: 58, alignment: .trailing)
                            .gridColumnAlignment(.trailing).fixedSize()
                            .figureSpoken(trendLabel(item, item.change))
                    }
                }
            }
        }
    }
}

/// Ratings as 9 pt dots 5 pt apart at the trailing edge, with the value as
/// written. The bold row's dots take the accent.
private struct ScoreFigure: View {
    @Environment(\.conversationTheme) private var theme
    let items: [Figure.Item]

    var body: some View {
        ChartRows(items: items, trailing: true) { item in
            HStack(spacing: 5) {
                ForEach(0..<item.slots, id: \.self) { slot in
                    ScoreDot(halves: min(max(item.filled - slot * 2, 0), 2),
                             fill: item.accent ? theme.accent : item.muted ? theme.figureQuiet : theme.muted)
                }
            }
            .accessibilityHidden(true)
        } value: { item in
            Text(item.value).font(theme.figureValue()).foregroundStyle(item.muted ? theme.muted : theme.text)
        }
    }
}

/// One 9 pt score dot: empty in a faint tone, or filled by halves.
private struct ScoreDot: View {
    @Environment(\.conversationTheme) private var theme
    let halves: Int
    let fill: Color

    var body: some View {
        Circle().fill(theme.text.opacity(0.12))
            .overlay(alignment: .leading) {
                Rectangle().fill(fill).frame(width: CGFloat(halves) * 4.5)
            }
            .clipShape(Circle())
            .frame(width: 9, height: 9)
    }
}

/// Rows split into shaded segments 2 pt apart on an 8 pt track, each
/// segment 100%, 65%, 40%, then 25% of the row's color, with each row's
/// total after it and a legend under them. With a shared scale a shorter
/// row ends short.
private struct StackFigure: View {
    @Environment(\.conversationTheme) private var theme
    let figure: Figure
    static let shades: [Double] = [1, 0.65, 0.40, 0.25]

    private var emphasized: Bool { figure.items.contains(where: \.accent) }

    /// The parts the track shows only by length, for VoiceOver.
    private func spoken(_ item: Figure.Item) -> String {
        let parts = zip(figure.headings, item.parts).map { name, part in "\(name) \(Int((Double(part) / 10).rounded()))%" }
        return ([item.value] + parts).joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ChartRows(items: figure.items) { item in
                StackTrack(item: item, fill: item.muted || (emphasized && !item.accent) ? theme.muted : theme.accent)
            } value: { item in
                Text(item.value).font(theme.figureValue()).foregroundStyle(item.muted ? theme.muted : theme.text)
                    .figureSpoken(spoken(item))
            }
            HStack(spacing: 16) {
                ForEach(Array(figure.headings.enumerated()), id: \.offset) { index, name in
                    HStack(spacing: 5) {
                        Circle().fill((emphasized ? theme.muted : theme.accent).opacity(Self.shades[min(index, 3)]))
                            .frame(width: 9, height: 9)
                        Text(name).font(theme.font(size: FigureType.note)).foregroundStyle(theme.muted)
                    }
                }
            }
            .accessibilityHidden(true)
        }
    }
}

/// A stack row's segments, over the part of the track its total spans.
private struct StackTrack: View {
    let item: Figure.Item
    let fill: Color

    var body: some View {
        Canvas { context, size in
            let gap: CGFloat = 2
            let shown = item.parts.filter { $0 > 0 }.count
            let room = max(0, size.width * CGFloat(item.scale) / 1000 - gap * CGFloat(max(shown - 1, 0)))
            var x: CGFloat = 0
            for (index, part) in item.parts.enumerated() where part > 0 {
                let width = room * CGFloat(part) / 1000
                let rect = CGRect(x: x, y: 0, width: max(width, 1), height: size.height)
                context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(fill.opacity(StackFigure.shades[min(index, 3)])))
                x += width + gap
            }
        }
        .frame(minWidth: 96, maxWidth: .infinity).frame(height: 8)
        .accessibilityHidden(true)
    }
}
