import Foundation

/// A unified diff split into file headers, hunks, and lines.
public struct UnifiedDiff: Equatable, Sendable {
    public enum Line: Equatable, Sendable {
        case header(String)
        case hunk(String)
        case line(ToolDiffLine.Kind, String)
    }
    /// What a source line is, as the terminal client's reference records it
    /// in `testdata/diffs`.
    public enum Kind: String, Sendable {
        case header, hunk, context, removed, added
    }
    public let lines: [Line]

    /// Whether output reads as a unified diff: a file header and a hunk.
    public static func matches(_ output: String) -> Bool {
        var header = false, previous = ""
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") || (line.hasPrefix("+++ ") && previous.hasPrefix("--- ")) { header = true }
            else if line.hasPrefix("@@ ") && header { return true }
            previous = String(line)
        }
        return false
    }

    /// Whether a Markdown fence's language is a diff.
    public static func isFenceLanguage(_ language: String) -> Bool {
        ["diff", "patch"].contains(language.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// Each line of source with its kind and the text shown after any marker.
    /// Lines from a file header up to its hunk, or its `+++` line, are header
    /// lines; inHunk is whether lines before any header are diff lines instead.
    public static func classify(_ source: String, inHunk start: Bool) -> [(kind: Kind, text: String)] {
        var trimmed = Substring(source)
        while trimmed.hasSuffix("\n") { trimmed = trimmed.dropLast() }
        guard !trimmed.isEmpty else { return [] }
        let source = trimmed.components(separatedBy: "\n")
        var result: [(kind: Kind, text: String)] = []
        var inHunk = start
        for (index, line) in source.enumerated() {
            let next = index + 1 < source.count ? source[index + 1] : ""
            let fileHeader = line.hasPrefix("diff --git ") || (line.hasPrefix("--- ") && next.hasPrefix("+++ "))
            if line.hasPrefix("@@") {
                inHunk = true
                result.append((.hunk, line))
            } else if fileHeader || !inHunk {
                // A header ends at its new path; what follows is its hunk.
                inHunk = line.hasPrefix("+++ ")
                result.append((.header, line))
            } else if line.hasPrefix("-") {
                result.append((.removed, String(line.dropFirst())))
            } else if line.hasPrefix("+") {
                result.append((.added, String(line.dropFirst())))
            } else {
                result.append((.context, line.hasPrefix(" ") ? String(line.dropFirst()) : line))
            }
        }
        return result
    }

    /// A diff from tool output, which starts at a file header.
    public init(_ output: String) { self.init(output, inHunk: false) }

    /// A Markdown diff fence, whose lines before any file header are changes.
    public init(fence source: String) { self.init(source, inHunk: true) }

    private init(_ source: String, inHunk: Bool) {
        lines = Self.classify(source, inHunk: inHunk).compactMap { kind, text in
            switch kind {
            // Name each file once, by its new path.
            case .header:
                guard text.hasPrefix("+++ ") else { return nil }
                let name = text.dropFirst(4)
                return .header(String(name.hasPrefix("b/") ? name.dropFirst(2) : name))
            case .hunk: return .hunk(text)
            case .context: return .line(.context, text)
            case .removed: return .line(.removed, text)
            case .added: return .line(.added, text)
            }
        }
    }
}
