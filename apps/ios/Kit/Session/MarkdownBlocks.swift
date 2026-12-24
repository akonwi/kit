import KitClient
import KitConversationUI
import KitPresentation
import KitStreamingMarkdown
import KitTranscript
import SwiftUI

/// A message's Markdown, drawn block by block from the shared projection.
struct MarkdownBlocks: View {
    let source: String

    var body: some View {
        let content = MarkdownContentCache.kit.content(for: source)
        BlockList(blocks: content.blocks, images: MarkdownImageResolver.references(source, content: content))
    }
}

struct StreamingReply: View {
    let stream: MarkdownStream

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let source = String(stream.document.source.prefix(stream.document.visibleCount))
            StreamingMarkdownView(stream: stream, color: Theme.text) { blocks in
                BlockList(blocks: blocks, images: MarkdownImageResolver.references(
                    source, content: MarkdownContent(source: source, links: .kit)))
            }
            let pending = stream.document.preview.pending
            if pending == .diagram || pending == .figure {
                KitSpinner(pending == .diagram ? "Mermaid" : stream.document.figureLabel)
                    .frame(maxWidth: .infinity, minHeight: 96)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.controlRadius))
            }
        }
        .allowsHitTesting(false)
        .assistantDraftStatus()
    }
}

private struct BlockList: View {
    let blocks: [MarkdownContent.Block]
    var images: [Int: MarkdownImageResolver.Reference] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(block: block, image: images[index])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension EnvironmentValues {
    /// Whether Markdown shows as a document, such as a Markdown file, with
    /// larger headings than a message's.
    @Entry var markdownDocument = false
}

/// One Markdown block, as a message or a Markdown file shows it.
struct MarkdownBlockView: View {
    let block: MarkdownContent.Block
    var image: MarkdownImageResolver.Reference? = nil
    @Environment(\.markdownDocument) private var document
    @Environment(\.markdownImages) private var resolver

    var body: some View {
        switch block {
        case .paragraph(let text):
            if let image {
                MarkdownImageView(resolver: resolver ?? .shared, reference: image, maxWidth: 480) {
                    Prose(text: text)
                }.loadsOnAppear()
            } else {
                Prose(text: text)
            }
        case .heading(let level, let text):
            let (size, line, weight) = Self.heading(level, document: document)
            Text(text)
                .font(.system(size: size, weight: weight))
                .lineSpacing(document ? line - size * 1.2 : 0)
                .foregroundStyle(Theme.text)
                .padding(.top, document && level > 1 ? 6 : 4)
                .accessibilityAddTraits(.isHeader)
        case .code(let language, let source):
            CodeBlock(language: language, source: source, labeled: false)
        case .mermaid(let diagram):
            MermaidBlock(diagram: diagram)
        case .figure(let figure):
            FigureBlockView(block: figure)
        case .quote(let blocks):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1).fill(Theme.strongBorder).frame(width: 2)
                BlockList(blocks: blocks).foregroundStyle(Theme.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .callout(let callout):
            CalloutView(callout: callout)
        case .list(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.marker)
                            .font(.system(size: 16).monospacedDigit())
                            .foregroundStyle(Theme.muted)
                            .frame(minWidth: 14, alignment: .trailing)
                        BlockList(blocks: item.blocks)
                    }
                }
            }
        case .table(let table):
            TableBlock(table: table)
        case .rule:
            Rectangle().fill(Theme.border).frame(height: 0.5).padding(.vertical, 6)
        case .properties(let properties):
            PropertiesBlock(properties: properties)
        }
    }
}

extension MarkdownBlockView {
    /// A heading's size, line height, and weight: a message's headings stay
    /// close to its text, on the font's own lines; a document's step down
    /// from a title.
    static func heading(_ level: Int, document: Bool) -> (CGFloat, CGFloat, Font.Weight) {
        if document {
            switch level {
            case 1: return (26, 32, .bold)
            case 2: return (20, 26, .bold)
            default: return (17, 22, .semibold)
            }
        }
        return (level == 1 ? 20 : level == 2 ? 18 : 16, 0, .semibold)
    }
}

/// Body text: 16 points on 24-point lines. A long press on its message
/// copies it or opens it to select from.
struct Prose: View {
    @Environment(\.sessionLinks) private var sessionLinks
    let text: AttributedString
    var size: CGFloat = 16
    var lineHeight: CGFloat = 24

    var body: some View {
        // Session mentions read as their sessions' titles.
        Text(SessionMentions.presented(text, links: sessionLinks))
            .font(.system(size: size))
            .lineSpacing(lineHeight - size * 1.2)
            .foregroundStyle(Theme.text)
            .tint(Theme.accent)
            // Every line, whatever height it's offered: measured in a list
            // item's row for a wider width than it gets, text would
            // otherwise end in an ellipsis.
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("prose")
    }
}

/// A GitHub alert: its kind in its color, then its blocks.
private struct CalloutView: View {
    let callout: Callout

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(callout.title.isEmpty ? callout.kind.label : "\(callout.kind.label) · \(callout.title)")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(color)
            BlockList(blocks: callout.blocks)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.controlRadius))
        .overlay(alignment: .leading) {
            Rectangle().fill(color).frame(width: 2)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius))
    }

    private var color: Color {
        switch callout.kind {
        case .note, .important: Theme.accent
        case .tip: Theme.success
        case .warning: Theme.warning
        case .caution: Theme.danger
        }
    }
}

/// A file's front matter as a card: each key, muted, in a column as wide as
/// the longest key and at most a third of the card, then its value,
/// wrapping under itself; a nested map's value is its YAML lines in code
/// type. Hairlines separate the rows.
struct PropertiesBlock: View {
    let properties: [MarkdownContent.Property]

    var body: some View {
        PropertiesLayout {
            ForEach(Array(properties.enumerated()), id: \.offset) { _, property in
                Text(property.key)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.muted)
                Text(property.value)
                    .font(property.raw ? .system(size: 13, design: .monospaced) : .system(size: 15))
                    .foregroundStyle(Theme.text)
                Rectangle().fill(Theme.border).frame(height: 0.5)
            }
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.border, lineWidth: 0.5))
    }
}

/// Lays out front matter's rows, each a key, its value, and a hairline
/// placed under every row but the last. The key column is as wide as the
/// widest key, up to a third of the width inside the padding.
struct PropertiesLayout: Layout {
    static let horizontalPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 8
    static let gap: CGFloat = 12

    struct Row: Equatable {
        var key: CGRect
        var value: CGRect
        var rule: CGRect?
    }

    /// Where each row's key, value, and rule go in a card `width` wide, or
    /// as wide as its widest key and value when nil, for keys and values
    /// whose ideal widths are given and whose heights `height` gives at a
    /// width, by row; `rule` is a rule's height.
    static func rows(width: CGFloat?, keys: [CGFloat], values: [CGFloat], rule: CGFloat,
                     height: (_ row: Int, _ key: Bool, _ width: CGFloat) -> CGFloat) -> (rows: [Row], size: CGSize) {
        let widest = keys.max() ?? 0
        let inset = 2 * horizontalPadding + gap
        let width = width ?? (inset + widest + (values.max() ?? 0))
        let keyWidth = min(widest, max(0, width - inset) / 3)
        let valueWidth = max(0, width - inset - keyWidth)
        var rows: [Row] = []
        var y: CGFloat = 0
        for index in keys.indices {
            let key = height(index, true, keyWidth), value = height(index, false, valueWidth)
            let top = y + verticalPadding
            var row = Row(key: CGRect(x: horizontalPadding, y: top, width: keyWidth, height: key),
                          value: CGRect(x: horizontalPadding + keyWidth + gap, y: top, width: valueWidth, height: value))
            y = top + max(key, value) + verticalPadding
            if index < keys.count - 1 {
                row.rule = CGRect(x: 0, y: y, width: width, height: rule)
                y += rule
            }
            rows.append(row)
        }
        return (rows, CGSize(width: width, height: y))
    }

    private func rows(_ subviews: Subviews, width: CGFloat?) -> (rows: [Row], size: CGSize) {
        let count = subviews.count / 3
        return Self.rows(width: width,
                         keys: (0..<count).map { subviews[$0 * 3].sizeThatFits(.unspecified).width },
                         values: (0..<count).map { subviews[$0 * 3 + 1].sizeThatFits(.unspecified).width },
                         rule: count > 1 ? subviews[2].sizeThatFits(ProposedViewSize(width: width, height: nil)).height : 0) {
            subviews[$0 * 3 + ($1 ? 0 : 1)].sizeThatFits(ProposedViewSize(width: $2, height: nil)).height
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        rows(subviews, width: proposal.width.flatMap { $0.isFinite ? $0 : nil }).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, row) in rows(subviews, width: bounds.width).rows.enumerated() {
            for (offset, frame) in [row.key, row.value].enumerated() {
                subviews[index * 3 + offset].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                                   proposal: ProposedViewSize(width: frame.width, height: frame.height))
            }
            if let frame = row.rule {
                subviews[index * 3 + 2].place(at: CGPoint(x: bounds.minX, y: bounds.minY + frame.minY),
                                              proposal: ProposedViewSize(width: frame.width, height: frame.height))
            } else {
                // The last row has no rule under it.
                subviews[index * 3 + 2].place(at: CGPoint(x: bounds.minX, y: bounds.maxY), proposal: .zero)
            }
        }
    }
}

/// A Markdown table, scrolling sideways when it's wider than the screen.
private struct TableBlock: View {
    let table: MarkdownContent.TableContent

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    ForEach(Array(table.header.enumerated()), id: \.offset) { index, cell in
                        Text(cell).font(.system(size: 15, weight: .semibold))
                            .gridColumnAlignment(alignment(index))
                    }
                }
                Rectangle().fill(Theme.border).frame(height: 0.5).gridCellUnsizedAxes(.horizontal)
                ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(cell).font(.system(size: 15))
                        }
                    }
                }
            }
            .foregroundStyle(Theme.text)
            .fixedSize()
        }
        .scrollIndicators(.hidden)
    }

    private func alignment(_ column: Int) -> HorizontalAlignment {
        guard column < table.alignments.count else { return .leading }
        switch table.alignments[column] {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}
