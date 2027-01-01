import KitConversationUI
import KitGrammars
import KitHighlighting
import KitPresentation
import KitTranscript
import SwiftUI

extension CodeSyntaxHighlighter {
    /// The app's highlighter, parsing with the grammars bundled in KitGrammars.
    static let shared = CodeSyntaxHighlighter(grammars: BundledSyntaxGrammars())
}

/// One line of a code card: its text, colored by syntax, its diff fill, and
/// whether it only heads the lines under it.
struct CodeLine: Equatable {
    enum Fill: Equatable { case none, added, removed }

    var text: AttributedString
    var fill: Fill = .none
    var muted = false
}

/// How a code card treats lines wider than it is.
enum CodeWrapping {
    /// They scroll sideways.
    case never
    /// They wrap, unless box drawings would lose their columns.
    case fixed
    /// They wrap until the reader turns Wrap off in the card's header.
    case offered
}

/// Fenced code or a tool's file content, colored by `syntax` once
/// highlighting finishes. A diff fills its added and removed lines.
struct CodeBlock: View {
    /// The code's language, which colors it unless `syntax` says otherwise
    /// and fills a diff's lines.
    let language: String
    let source: String
    /// What the card's header names it, if anything.
    var label = ""
    /// The language to color the code as, when it differs from `language`.
    var syntax: String?
    /// The color of text that has no syntax color.
    var tone: Color = Theme.text
    var wrapping = CodeWrapping.never
    /// The colored lines and the code they were colored for.
    @State private var colored: (request: CodeHighlightRequest, lines: [AttributedString])?
    /// A file's find marks, by the source of the code they're in.
    @Environment(\.findCodeMarks) private var findMarks
    @Environment(\.fenceWrapPosition) private var position
    private var choice = FenceWrapChoice()

    init(language: String, source: String, label: String = "", syntax: String? = nil, tone: Color = Theme.text, wrapping: CodeWrapping = .never) {
        self.language = language
        self.source = source
        self.label = label
        self.syntax = syntax
        self.tone = tone
        self.wrapping = wrapping
    }

    private var request: CodeHighlightRequest { .init(source: source, language: syntax ?? language) }

    private var lines: [CodeLine] {
        let colored = colored?.request == request ? colored!.lines : CodeColoring.lines(source, spans: [])
        let texts = FindMarks.apply(findMarks[source] ?? [], toLines: colored)
        return UnifiedDiff.isFenceLanguage(language) ? CodeColoring.diff(source, texts: texts) : texts.map { CodeLine(text: $0) }
    }

    var body: some View {
        let card = FenceWrapCard(position: position, language: language, source: source)
        let offered = choice.binding(card)
        let wraps = switch wrapping {
        case .never: false
        case .fixed: card.wrapsByDefault
        case .offered: offered.wrappedValue
        }
        CodeCard(label: label, lines: lines, copy: source, tone: tone,
                 lineHeight: UnifiedDiff.isFenceLanguage(language) ? 20 : 18,
                 wraps: wraps, wrap: wrapping == .offered ? offered : nil)
            .task(id: request) {
                let current = request
                guard let spans = await CodeColoring.spans(for: current) else { return }
                colored = (current, CodeColoring.lines(current.source, spans: spans))
            }
    }
}

/// An edit's changed lines, filled by kind and colored by `syntax`: removed
/// lines as the old text reads, added and unchanged lines as the new text.
struct EditDiffBlock: View {
    let lines: [ToolDiffLine]
    let syntax: String
    @State private var colored: (lines: [ToolDiffLine], code: [CodeLine])?

    var body: some View {
        CodeCard(label: "", lines: colored?.lines == lines ? colored!.code : CodeColoring.diff(lines),
                 copy: CodeColoring.diffText(lines))
            .task(id: lines) {
                let current = lines
                let sides = CodeColoring.sides(current)
                guard let old = await CodeColoring.spans(for: .init(source: sides.old, language: syntax)),
                      let new = await CodeColoring.spans(for: .init(source: sides.new, language: syntax)),
                      !Task.isCancelled else { return }
                colored = (current, CodeColoring.diff(current, oldSpans: old, newSpans: new))
            }
    }
}

/// A fenced block's card, which a long press copies `copy` from.
/// `accessory` sits at the label's end, and keeps the header when there's no
/// label.
struct FenceCard<Content: View, Accessory: View>: View {
    let label: String
    let copy: String
    var copyTitle = "Copy"
    var wrap: Binding<Bool>?
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    var body: some View {
        MarkdownFence(title: label, copyTitle: copyTitle, copy: { UIPasteboard.general.string = copy }, wrap: wrap,
                      accessory: accessory, content: content)
    }
}

extension FenceCard where Accessory == EmptyView {
    init(label: String, copy: String, copyTitle: String = "Copy", wrap: Binding<Bool>? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(label: label, copy: copy, copyTitle: copyTitle, wrap: wrap, accessory: { EmptyView() }, content: content)
    }
}

/// Code lines in a card, wrapped or scrolling sideways. A long press copies
/// `copy`.
private struct CodeCard: View {
    let label: String
    let lines: [CodeLine]
    let copy: String
    var tone: Color = Theme.text
    var lineHeight: CGFloat = 18
    var wraps = false
    var wrap: Binding<Bool>?
    /// The visible width, so line fills reach the card's edge.
    @State private var width: CGFloat = 0

    var body: some View {
        FenceCard(label: label, copy: copy, copyTitle: "Copy Code", wrap: wrap) {
            if wraps {
                code
            } else {
                ScrollView(.horizontal) {
                    code.frame(minWidth: width, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            }
        }
    }

    /// Lines with fills are a row each, so a fill covers its whole line.
    @ViewBuilder private var code: some View {
        if lines.contains(where: { $0.fill != .none || $0.muted }) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    CodeText(lines: [line.text], tone: line.muted ? Theme.muted : tone, lineHeight: lineHeight,
                             signed: !line.muted)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(fill(line.fill))
                }
            }
            .padding(.vertical, 6)
        } else {
            CodeText(lines: lines.map(\.text), tone: tone, lineHeight: lineHeight)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func fill(_ fill: CodeLine.Fill) -> Color {
        switch fill {
        case .added: Theme.diffAdded
        case .removed: Theme.diffRemoved
        case .none: .clear
        }
    }
}

/// Colors code by its syntax roles, the way the Mac's default palette does.
enum CodeColoring {
    /// The spans of a request, or nil when its language has no grammar or
    /// highlighting fails, so the code stays plain.
    static func spans(for request: CodeHighlightRequest) async -> [SyntaxSpan]? {
        guard CodeSyntaxHighlighter.canonicalLanguage(request.language) != nil,
              let spans = try? await CodeSyntaxHighlighter.shared.spans(for: request),
              !spans.isEmpty else { return nil }
        return spans
    }

    /// Each line of `source` with its spans colored. A trailing newline adds
    /// no line.
    static func lines(_ source: String, spans: [SyntaxSpan]) -> [AttributedString] {
        var texts = source.components(separatedBy: "\n")
        if texts.count > 1, texts.last == "" { texts.removeLast() }
        return lines(texts, spans: spans)
    }

    /// Each of `texts`, the lines of one source, with its spans colored.
    /// Spans are applied in order, so a later span wins where two overlap.
    static func lines(_ texts: [String], spans: [SyntaxSpan]) -> [AttributedString] {
        var starts: [Int] = []
        var offset = 0
        for text in texts {
            starts.append(offset)
            offset += text.utf16.count + 1
        }
        var lines = texts.map { AttributedString($0) }
        guard !lines.isEmpty else { return lines }
        for span in spans {
            // The last line starting at or before the span.
            var low = 0, high = starts.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if starts[middle] <= span.range.location { low = middle } else { high = middle - 1 }
            }
            var index = low
            while index < lines.count, starts[index] < NSMaxRange(span.range) {
                let lineRange = NSRange(location: starts[index], length: texts[index].utf16.count)
                let overlap = NSIntersectionRange(lineRange, span.range)
                if overlap.length > 0,
                   let range = Range(NSRange(location: overlap.location - starts[index], length: overlap.length),
                                     in: lines[index]) {
                    lines[index][range].foregroundColor = color(span.role)
                }
                index += 1
            }
        }
        return lines
    }

    /// The old and new text an edit's lines come from: removed and unchanged
    /// lines, then added and unchanged ones.
    static func sides(_ lines: [ToolDiffLine]) -> (old: String, new: String) {
        (lines.filter { $0.kind != .added }.map(\.text).joined(separator: "\n"),
         lines.filter { $0.kind != .removed }.map(\.text).joined(separator: "\n"))
    }

    /// An edit's lines, each after its +, -, or blank marker, colored with
    /// the spans of its side.
    static func diff(_ lines: [ToolDiffLine], oldSpans: [SyntaxSpan] = [],
                     newSpans: [SyntaxSpan] = []) -> [CodeLine] {
        let old = Self.lines(lines.filter { $0.kind != .added }.map(\.text), spans: oldSpans)
        let new = Self.lines(lines.filter { $0.kind != .removed }.map(\.text), spans: newSpans)
        var oldIndex = 0, newIndex = 0
        return lines.map { line in
            switch line.kind {
            case .removed:
                defer { oldIndex += 1 }
                return CodeLine(text: AttributedString("- ") + old[oldIndex], fill: .removed)
            case .added:
                defer { newIndex += 1 }
                return CodeLine(text: AttributedString("+ ") + new[newIndex], fill: .added)
            case .context:
                defer { oldIndex += 1; newIndex += 1 }
                return CodeLine(text: AttributedString("  ") + new[newIndex])
            }
        }
    }

    /// An edit's lines as diff text, for copying.
    static func diffText(_ lines: [ToolDiffLine]) -> String {
        lines.map { line in
            switch line.kind {
            case .added: "+ " + line.text
            case .removed: "- " + line.text
            case .context: "  " + line.text
            }
        }.joined(separator: "\n")
    }

    /// Fenced diff text's lines as written, with its changes filled and its
    /// hunk and file headings muted.
    static func diff(_ source: String, texts: [AttributedString]) -> [CodeLine] {
        let kinds = UnifiedDiff.classify(source, inHunk: true).map(\.kind)
        return texts.enumerated().map { index, text in
            switch index < kinds.count ? kinds[index] : .context {
            case .added: CodeLine(text: text, fill: .added)
            case .removed: CodeLine(text: text, fill: .removed)
            case .header, .hunk: CodeLine(text: text, muted: true)
            case .context: CodeLine(text: text)
            }
        }
    }

    /// A syntax role's color.
    static func color(_ role: String) -> Color {
        switch role {
        case "comment": Theme.muted
        case "string", "escape": Theme.success
        case "keyword", "keywordType", "function", "type", "builtin": Theme.accent
        default: Theme.text
        }
    }
}
