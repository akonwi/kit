import Foundation

/// The line-oriented mindmap subset shared with the reference renderer.
public struct MindmapDiagram: Equatable, Sendable {
    public enum Shape: Equatable, Sendable {
        case plain, box, round, circle
    }

    public struct Node: Equatable, Sendable {
        public let id: String
        public let label: String
        public let shape: Shape
        /// The node containing this one, or nil for the root.
        public let parent: Int?
    }

    public let title: String
    public let nodes: [Node]

    private static let explicitID = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_-]+$"#)

    private static func isExplicitID(_ value: String) -> Bool {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return explicitID.firstMatch(in: value, range: range) != nil
    }

    private static func unsupported(_ line: String) -> NotDrawn {
        NotDrawn("unsupported mindmap node `\(line)`")
    }

    private static func node(_ line: String, parent: Int?) throws -> Node {
        if line.contains("::") { throw unsupported(line) }

        func explicit(open: String, close: String, shape: Shape) -> Node? {
            guard let opening = line.range(of: open), line.hasSuffix(close) else { return nil }
            let id = String(line[..<opening.lowerBound])
            let labelStart = opening.upperBound
            let labelEnd = line.index(line.endIndex, offsetBy: -close.count)
            guard labelStart < labelEnd, isExplicitID(id) else { return nil }
            let label = Go.trimSpace(String(line[labelStart..<labelEnd]))
            let delimiters = shape == .box ? CharacterSet(charactersIn: "[]") : CharacterSet(charactersIn: "()")
            guard !label.isEmpty, label.rangeOfCharacter(from: delimiters) == nil else {
                return nil
            }
            return Node(id: id, label: label, shape: shape, parent: parent)
        }

        if let parsed = explicit(open: "((", close: "))", shape: .circle) { return parsed }
        if let parsed = explicit(open: "[", close: "]", shape: .box) { return parsed }
        if let parsed = explicit(open: "(", close: ")", shape: .round) { return parsed }
        if line.contains("[") || line.contains("]") || line.contains("(") || line.contains(")") {
            throw unsupported(line)
        }
        guard !line.isEmpty else { throw unsupported(line) }
        return Node(id: line, label: line, shape: .box, parent: parent)
    }

    static func parse(_ parts: Mermaid.Parts) throws -> MindmapDiagram {
        guard parts.header == "mindmap" else { throw NotDrawn("unexpected text after `mindmap`") }

        var nodes: [Node] = []
        var indents: [Int] = []
        var ancestors: [Int] = []

        for sourceLine in parts.body {
            let trimmed = Go.trimSpace(sourceLine)
            if trimmed.isEmpty || Go.hasPrefix(trimmed, "%%") { continue }

            var indent = 0
            for character in sourceLine {
                if character == " " { indent += 1; continue }
                if character == "\t" { throw NotDrawn("mindmap indentation uses spaces, not tabs") }
                break
            }
            if nodes.count >= 60 { throw NotDrawn("more than 60 mindmap nodes") }
            let line = trimmed
            let parent: Int?
            if nodes.isEmpty {
                indents = [indent]
                ancestors = [0]
                parent = nil
            } else if indent > indents.last! {
                indents.append(indent)
                ancestors.append(nodes.count)
                if indents.count > 12 { throw NotDrawn("more than 12 mindmap levels") }
                parent = ancestors[ancestors.count - 2]
            } else {
                guard let level = indents.lastIndex(of: indent) else {
                    throw NotDrawn("mindmap dedent does not match an earlier level")
                }
                if level == 0 { throw NotDrawn("a mindmap must have exactly one root") }
                indents.removeSubrange((level + 1)..<indents.count)
                ancestors.removeSubrange((level + 1)..<ancestors.count)
                parent = ancestors[level - 1]
                ancestors[level] = nodes.count
            }

            nodes.append(try node(line, parent: parent))
        }
        if nodes.isEmpty { throw NotDrawn("the mindmap has no nodes") }
        return MindmapDiagram(title: parts.title, nodes: nodes)
    }
}
