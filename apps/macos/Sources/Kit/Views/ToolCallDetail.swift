import AppKit
import KitConversationUI
import KitPresentation
import KitTranscript
import SwiftUI

/// The detail well of an open tool row. Content is laid out per tool; every
/// well stops at 14 lines and scrolls.
struct ToolCallDetail: View {
    @Environment(\.mica) private var theme
    @Environment(\.transcriptToolContext) private var context
    @Environment(\.textComments) private var comments
    let tool: ToolActivity
    let workspace: WorkspaceState
    var presentation: ToolPresentation? = nil

    /// Fourteen 18 pt lines and the well's vertical padding.
    static let maximumHeight: CGFloat = 14 * 18 + 18
    /// Content aligns with the row's title, past the icon column.
    static let inset: CGFloat = 34

    @State private var contentHeight: CGFloat = 1

    private var value: ToolPresentation { presentation ?? ToolPresentation(tool, servers: context.servers) }

    var body: some View {
        KitScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 8) {
                content
                TranscriptAttachments(attachments: (tool.attachments ?? []).filter { tool.name != "show_image" || !$0.isImage })
                    .padding(.horizontal, Self.inset)
                if tool.contentTruncated == true {
                    Text("Output truncated").font(.kit(size: 11)).foregroundStyle(theme.muted)
                        .padding(.leading, Self.inset)
                }
            }
            .font(.kit(size: 12)).foregroundStyle(theme.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8).padding(.bottom, 10)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        // A running command's well follows the end of its output.
        .defaultScrollAnchor(tool.running && tool.bashCommand != nil ? .bottom : .top)
        .frame(height: min(max(1, contentHeight), Self.maximumHeight))
    }

    @ViewBuilder private var content: some View {
        if tool.bashCommand != nil {
            command
        } else if value.server != nil {
            padded { structured(tool.output) }
        } else if let run = value.programRun {
            programRun(run)
        } else if tool.failed && !["create_session", "delete_session", "peer_session"].contains(tool.name) {
            padded { mono(output, color: theme.danger) }
        } else {
            switch tool.name {
            case "create_session": padded { created }
            case "delete_session": padded { deletedSessions }
            case "peer_session": padded { PeerSessionDetail(value: PeerSessionPresentation(tool)) }
            case "read":
                if value.readContent.isEmpty { padded { note("Empty file") } }
                else { padded { numbered(value.readContent, from: value.startLine, language: value.language) } }
                if value.readTruncated { padded { note("Read output truncated") } }
            case "write":
                if let content = value.string("content") { padded { numbered(content, from: 1, language: value.language) } }
                else { padded { mono(output) } }
            case "edit", "edit_scratchpad":
                if value.edits.isEmpty { padded { mono(output) } }
                else { edits }
            case "subagent", "subagent_post": padded { agent }
            case "grep":
                if let matches = value.matches, !matches.isEmpty { padded { searchResults(matches) } }
                else { padded { mono(output) } }
            case "find", "glob": padded { paths(base: nil) }
            case "ls": padded { paths(base: value.string("path")) }
            case "confirm_from_user", "input_from_user", "select_from_user", "guided_questions": padded { ask }
            case "show_image", "inspect_image": EmptyView()
            default:
                if value.pluginTool == nil, let arguments = tool.arguments, !arguments.isEmpty, arguments != "{}" {
                    padded { mono(Self.pretty(arguments), color: theme.muted) }
                }
                padded { structured(tool.output) }
            }
        }
    }

    private var output: String { tool.output.isEmpty ? "No text output recorded." : tool.output }

    private func padded(@ViewBuilder _ content: () -> some View) -> some View {
        content().padding(.leading, Self.inset).padding(.trailing, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func mono(_ text: String, color: Color? = nil) -> some View {
        // Words a waiting comment is on are marked, as in a reply. Drawn in
        // an AppKit text field so the marks can be found in its layout.
        let marks = comments?.marks(in: TextCommentSource.toolScope(tool.id)) ?? []
        let attributed = marks.isEmpty ? AttributedString(text) : TextCommentMarking.marked(AttributedString(text), marks, theme: theme)
        let mono = Typography.shared.font(size: 11, weight: .regular, mono: true)
        return SelectableText(value: attributed, color: NSColor(color ?? theme.text),
                              font: mono, codeFont: mono, lineSpacing: 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.kit(size: 11)).foregroundStyle(theme.muted)
    }

    private func caption(_ text: String) -> some View {
        Text(text.uppercased()).font(.kit(size: 10, weight: .medium)).tracking(0.8).foregroundStyle(theme.muted)
    }

    // MARK: Commands

    @ViewBuilder private var command: some View {
        padded { mono("$ " + (tool.bashCommand ?? ""), color: theme.muted) }
        if !tool.output.isEmpty {
            if !tool.running, UnifiedDiff.matches(tool.output) {
                UnifiedDiffView(diff: UnifiedDiff(tool.output))
            } else {
                padded { mono(tool.output) }
            }
        }
    }

    // MARK: Files

    private func numbered(_ source: String, from start: Int, language: String) -> some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 12) {
                Text(ToolPresentation.lines(source).indices.map { String(start + $0) }.joined(separator: "\n"))
                    .font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.strongBorder)
                    .multilineTextAlignment(.trailing).accessibilityHidden(true)
                HighlightedCodeText(language: language, source: source, fontSize: 11)
                    .fixedSize(horizontal: true, vertical: true)
            }
        }.defaultScrollAnchor(.topLeading, for: .alignment).scrollIndicators(.never)
    }

    @ViewBuilder private var edits: some View {
        let all = value.edits
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(all.enumerated()), id: \.offset) { index, edit in
                if index > 0 {
                    DashedRule().padding(.leading, Self.inset).padding(.trailing, 12).frame(height: 18)
                }
                DiffRows(lines: ToolDiffLine.build(edit))
                if let notice = edit.newlineNotice {
                    note(notice).padding(.leading, Self.inset).padding(.top, 4)
                }
            }
        }
    }

    private func searchResults(_ matches: [ToolPresentation.Match]) -> some View {
        let paths = matches.reduce(into: [String]()) { if !$0.contains($1.path) { $0.append($1.path) } }
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(paths.enumerated()), id: \.element) { index, path in
                FileLink(text: path, path: path, monospaced: false, cwd: context.cwd, workspace: workspace)
                    .padding(.top, index == 0 ? 0 : 6)
                ForEach(Array(matches.filter { $0.path == path }.enumerated()), id: \.offset) { _, match in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(String(match.line)).foregroundStyle(theme.strongBorder)
                        Text(emphasized(match.text)).lineLimit(1).textSelection(.enabled)
                    }.font(.kit(size: 11, design: .monospaced))
                }
            }
        }
    }

    private func emphasized(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let pattern = value.string("pattern"),
              let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let range = Range(match.range, in: text), let attributed = Range(range, in: result) {
                result[attributed].backgroundColor = theme.accent.opacity(0.18)
                result[attributed].font = .kit(size: 11, weight: .semibold, design: .monospaced)
            }
        }
        return result
    }

    /// Found or listed paths. Files open; folders, listed first, are muted.
    @ViewBuilder private func paths(base: String?) -> some View {
        let entries = ToolPresentation.lines(tool.output).filter { !$0.hasPrefix("[") && !$0.isEmpty }
        if tool.output.isEmpty || tool.output.hasPrefix("No ") {
            mono(output, color: theme.muted)
        } else {
            let folders = entries.filter { $0.hasSuffix("/") }, files = entries.filter { !$0.hasSuffix("/") }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(folders, id: \.self) { folder in
                    Text(folder).font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
                        .frame(height: 18)
                }
                ForEach(files, id: \.self) { file in
                    FileLink(text: file, path: base.map { ($0 as NSString).appendingPathComponent(file) } ?? file,
                             monospaced: true, cwd: context.cwd, workspace: workspace)
                        .frame(height: 18)
                }
            }
        }
    }

    // MARK: Agents and sessions

    @ViewBuilder private var agent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let task = value.string("message"), !task.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    caption(value.isSubagentPost ? "Message" : "Task")
                    MarkdownView(source: task)
                }
            }
            // A delivered message's output is only its delivery, which the
            // row's fact shows.
            if !tool.output.isEmpty, !value.isSubagentPost {
                if value.string("message")?.isEmpty == false { Rule() }
                VStack(alignment: .leading, spacing: 3) {
                    caption("Result")
                    MarkdownView(source: tool.output)
                }
            }
        }
    }

    // MARK: Programs

    /// A program run: the program, then a rule across the well and its
    /// answer, or the error that stopped it. While it runs, its output is the
    /// calls it has begun, which the well leaves out.
    @ViewBuilder private func programRun(_ run: ProgramRunPresentation) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if run.length != nil {
                padded { numbered(run.program, from: 1, language: "javascript") }
            }
            if !tool.running {
                if run.length != nil { Rule().frame(height: 18) }
                padded {
                    if tool.failed { mono(output, color: theme.danger) } else { structured(tool.output) }
                }
            }
        }
    }

    @ViewBuilder private var created: some View {
        let session = CreatedSessionPresentation(tool)
        VStack(alignment: .leading, spacing: 6) {
            if !session.directory.isEmpty { field("Folder") { mono(session.directory) } }
            if let prompt = session.prompt { field("Prompt") { MarkdownView(source: prompt) } }
            if session.failed || session.sessionID == nil {
                Text(session.result).foregroundStyle(session.failed ? theme.danger : theme.muted).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var deletedSessions: some View {
        let value = DeletedSessionsPresentation(tool)
        VStack(alignment: .leading, spacing: 6) {
            if !value.deleted.isEmpty {
                field("Deleted") { Text(value.deleted.joined(separator: "\n")).textSelection(.enabled) }
            }
            ForEach(Array(value.failures.enumerated()), id: \.offset) { _, failure in
                field("Kept") { Text("\(failure.name): \(failure.reason)").textSelection(.enabled) }
            }
            if value.declined {
                Text("Declined").foregroundStyle(theme.muted)
            } else if value.failed, let result = value.result {
                Text(result).foregroundStyle(theme.danger).textSelection(.enabled)
            }
        }
    }

    private func field(_ label: String, @ViewBuilder _ value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(theme.muted).frame(width: 64, alignment: .leading)
            value()
        }
    }

    // MARK: Questions for the user

    @ViewBuilder private var ask: some View {
        let ask = value.ask
        VStack(alignment: .leading, spacing: 6) {
            if let detail = ask.detail { MarkdownView(source: detail)
                .environment(\.markdownTextStyle, MarkdownTextStyle(color: NSColor(theme.muted))) }
            if tool.name == "guided_questions" {
                ForEach(Array(ask.answers.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(item.question).foregroundStyle(theme.muted).frame(width: 200, alignment: .leading)
                        Text(item.answer ?? "Skipped").foregroundStyle(item.answer == nil ? theme.muted : theme.text)
                            .textSelection(.enabled)
                    }
                }
            } else if let answer = ask.answer {
                Text(answer).textSelection(.enabled)
            } else if let outcome = ask.outcome, ask.detail != nil {
                Text(outcome).foregroundStyle(outcome == "Cancelled" ? theme.muted : theme.text)
            }
        }
    }

    // MARK: Structured output

    /// Output that parses as JSON is pretty-printed; anything else is plain.
    private func structured(_ text: String) -> some View {
        mono(tool.output.isEmpty ? output : Self.pretty(text), color: tool.output.isEmpty ? theme.muted : nil)
    }

    static func pretty(_ text: String) -> String {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              object is [Any] || object is [String: Any],
              let formatted = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let result = String(data: formatted, encoding: .utf8) else { return text }
        return result
    }
}

/// Changed lines with a marker column under the row's icon.
private struct DiffRows: View {
    @Environment(\.mica) private var theme
    let lines: [ToolDiffLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                DiffLineRow(kind: line.kind, text: line.text)
            }
        }
    }
}

/// One changed or context line on its fill, its marker in the inset. A long
/// line wraps under its indentation, on the fill, with the marker on its
/// first row only; unwrapped, it stays one row as long as the line.
private struct DiffLineRow: View {
    @Environment(\.mica) private var theme
    let kind: ToolDiffLine.Kind
    let text: String
    var style = UnifiedDiffView.Style.well
    var wraps = true

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(kind == .added ? "+" : kind == .removed ? "−" : "")
                .foregroundStyle(!style.tintsText ? theme.text : kind == .added ? theme.success : theme.danger)
                .padding(.leading, style.leading ?? 0)
                .frame(width: style.inset, height: style.rowHeight, alignment: style.leading == nil ? .center : .leading)
                .accessibilityLabel(kind == .added ? "Added" : kind == .removed ? "Removed" : "")
            if wraps {
                UnifiedDiffView.wrapping(text.isEmpty ? " " : text, style: style, color: foreground)
                    .padding(.trailing, 12)
            } else {
                Text(text.isEmpty ? " " : text)
                    .foregroundStyle(foreground).lineLimit(1).textSelection(.enabled)
                    .frame(height: style.rowHeight)
                Spacer(minLength: 12)
            }
        }
        .font(.kit(size: style.fontSize, design: .monospaced))
        .background(background)
    }

    private var foreground: Color {
        guard style.tintsText else { return theme.text }
        return switch kind {
        case .added: theme.text.mix(with: theme.success, by: 0.45)
        case .removed: theme.text.mix(with: theme.danger, by: 0.45)
        case .context: theme.text
        }
    }
    private var background: Color {
        switch kind {
        case .added: theme.token("diffAddedBg", fallback: theme.success.opacity(0.1))
        case .removed: theme.token("diffRemovedBg", fallback: theme.danger.opacity(0.1))
        case .context: .clear
        }
    }
}

private struct DashedRule: View {
    @Environment(\.mica) private var theme
    var body: some View {
        GeometryReader { geometry in
            Path { path in
                path.move(to: CGPoint(x: 0, y: geometry.size.height / 2))
                path.addLine(to: CGPoint(x: geometry.size.width, y: geometry.size.height / 2))
            }.stroke(theme.border, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
    }
}

/// A path in a well that opens its file on the session's server: in the
/// workspace when it lies there, otherwise as a host file.
private struct FileLink: View {
    @Environment(\.mica) private var theme
    let text: String
    let path: String
    let monospaced: Bool
    let cwd: String?
    let workspace: WorkspaceState
    @State private var hovering = false

    var body: some View {
        let label = Text(text)
            .font(monospaced ? .kit(size: 11, design: .monospaced) : .kit(size: 12, weight: .medium))
            .lineLimit(1).truncationMode(.head)
        if let pane = FilePaths.serverPane(for: path, cwd: cwd) {
            Button { workspace.open(pane) } label: { label }
                .buttonStyle(.plain)
                .foregroundStyle(hovering ? theme.accent : theme.text)
                .onHover { hovering = $0 }
                .pointerStyle(TranscriptClickable.wellFilePath.pointerStyle)
                .help("Open \(Self.name(pane))")
        } else {
            label.foregroundStyle(theme.text)
        }
    }

    /// The path a help tag names: the workspace path, or the host path.
    private static func name(_ pane: WorkspacePane) -> String {
        switch pane {
        case .file(let path), .hostFile(let path): path
        default: pane.title
        }
    }
}

/// A unified diff's rows: file names, muted hunks, and changed lines on the
/// diff fills with their marker in the inset. Long lines wrap at the width
/// it's given, each continuing two columns past its own indentation, or
/// stay one row each when `wraps` is off, for a view that scrolls sideways.
struct UnifiedDiffView: View {
    @Environment(\.mica) private var theme
    let diff: UnifiedDiff
    var style = Style.well
    var wraps = true

    /// How the rows sit in what holds them.
    @MainActor struct Style {
        let fontSize: CGFloat
        /// The height of each row a line lays out on.
        let rowHeight: CGFloat
        /// Where the signs start, or nil to center them in the inset.
        let leading: CGFloat?
        /// Where file names, hunks and changed lines start.
        let inset: CGFloat
        /// Whether changed text takes some of its fill's color.
        let tintsText: Bool

        /// In a tool call's well, in line with its other content.
        static let well = Style(fontSize: 11, rowHeight: 18, leading: nil, inset: ToolCallDetail.inset, tintsText: true)
        /// In a Markdown fence, one column after the signs.
        static var fence: Style {
            let font = Typography.shared.font(size: 12, mono: true)
            let column = NSAttributedString(string: " ", attributes: [.font: font]).size().width
            return Style(fontSize: 12, rowHeight: 20, leading: 14, inset: 14 + column, tintsText: false)
        }
    }

    /// Columns past a wrapped line's indentation that its rest starts at.
    static let continuationIndent = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(diff.lines.enumerated()), id: \.offset) { _, line in
                switch line {
                case .header(let name):
                    Text(name).font(.kit(size: 12, weight: .medium))
                        .padding(.leading, style.leading ?? style.inset).padding(.trailing, 12).padding(.top, 6).padding(.bottom, 2)
                case .hunk(let text) where wraps:
                    Self.wrapping(text, style: style, color: theme.muted)
                        .padding(.leading, style.leading ?? style.inset).padding(.trailing, 12)
                case .hunk(let text):
                    Text(text).font(.kit(size: style.fontSize, design: .monospaced)).foregroundStyle(theme.muted)
                        .lineLimit(1).padding(.leading, style.leading ?? style.inset).frame(height: style.rowHeight)
                case .line(let kind, let text):
                    DiffLineRow(kind: kind, text: text, style: style, wraps: wraps)
                }
            }
        }
    }

    /// Selectable monospaced text that wraps at the width it's given, a
    /// row's height a line, continuing under its indentation.
    static func wrapping(_ text: String, style: Style, color: Color) -> some View {
        CodeTextView(source: text, font: Typography.shared.font(size: style.fontSize, mono: true), color: NSColor(color),
                     continuationIndent: continuationIndent, lineHeight: style.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    /// The text style and leading rule of a disclosed transcript detail.
    func disclosureDetail() -> some View { modifier(DisclosureDetail()) }
}

private struct DisclosureDetail: ViewModifier {
    @Environment(\.mica) private var theme
    func body(content: Content) -> some View {
        content
            .font(.kit(size: 11)).foregroundStyle(theme.text)
            .padding(.leading, 12)
            .overlay(alignment: .leading) { Rectangle().fill(theme.border).frame(width: 1) }
    }
}
