import Foundation

/// The class diagram grammar shared with `apps/cli/tui/mermaid/class_diagram.ard`.
public struct ClassDiagram: Equatable, Sendable {
    public struct Class: Equatable, Sendable {
        public let id: String
        public fileprivate(set) var label: String
        public fileprivate(set) var attributes: [String] = []
        public fileprivate(set) var methods: [String] = []
    }

    public struct Relation: Equatable, Sendable {
        public let from: Int
        public let to: Int
        public let connector: String
        public let fromCount: String
        public let toCount: String
        public let label: String
    }

    public let title: String
    public let direction: DiagramDirection
    public let classes: [Class]
    public let relations: [Relation]

    private static let id = "([A-Za-z0-9_]+)"
    private static let declaration = try! NSRegularExpression(pattern: #"^class[ \t]+"# + id + #"(?:[ \t]*\["([^"]+)"\])?[ \t]*(\{)?\z"#)
    private static let member = try! NSRegularExpression(pattern: "^" + id + #"[ \t]*:([^\n]*)\z"#)
    private static let relation = try! NSRegularExpression(pattern: "^" + id
        + #"[ \t]*(?:"([^"]+)"[ \t]*)?((?:<\||<|\*|o)?(?:--|\.\.)(?:\|>|>|\*|o)?)([ \t]*)(?:"([^"]+)"[ \t]*)?"#
        + id + #"[ \t]*(?::([^\n]*))?\z"#)

    private static func captures(_ pattern: NSRegularExpression, _ line: String) -> [String]? {
        guard let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        // Regex capture ranges are UTF-16, and may cut across a grapheme.
        let text = line as NSString
        return (1..<match.numberOfRanges).map {
            let range = match.range(at: $0)
            return range.location == NSNotFound ? "" : text.substring(with: range)
        }
    }

    /// Reads bounded class diagram source; `nil` means a different diagram type.
    public static func read(_ source: String) -> Result<ClassDiagram, NotDrawn>? {
        guard source.size <= Mermaid.maxSource else {
            return .failure(NotDrawn("the source is larger than \(Mermaid.maxSource / 1024) KiB"))
        }
        let parts = Mermaid.read(source)
        guard Mermaid.firstWord(parts.header) == "classDiagram" else { return nil }
        do {
            guard parts.failure == "" else { throw NotDrawn(parts.failure) }
            return .success(try parse(parts))
        } catch let reason as NotDrawn {
            return .failure(reason)
        } catch {
            return .failure(NotDrawn(String(describing: error)))
        }
    }

    static func parse(_ parts: Mermaid.Parts) throws -> ClassDiagram {
        guard parts.header == "classDiagram" else { throw NotDrawn("unexpected text after `classDiagram`") }
        var classes: [Class] = []
        var relations: [Relation] = []
        var ids: [String: Int] = [:]
        var direction: DiagramDirection = .down
        var opened: Int?
        var statements = 0

        func index(_ id: String) throws -> Int {
            if let found = ids[id] { return found }
            guard classes.count < 60 else { throw NotDrawn("more than 60 classes") }
            let at = classes.count
            classes.append(Class(id: id, label: id))
            ids[id] = at
            return at
        }

        func addMember(_ raw: String, to at: Int) throws {
            let shown = Go.trimSpace(raw)
            guard !shown.isEmpty else { throw NotDrawn("a member of `\(classes[at].id)` is empty") }
            guard !shown.utf8.contains(where: { $0 == 123 || $0 == 125 || $0 == 59 }) else {
                throw NotDrawn("unsupported class member `\(shown)`")
            }
            if shown.utf8.contains(40) {
                classes[at].methods.append(shown)
            } else {
                classes[at].attributes.append(shown)
            }
        }

        for raw in parts.body {
            let line = Go.trimSpace(raw)
            guard line != "", !Go.hasPrefix(line, "%%") else { continue }
            statements += 1
            guard statements <= 200 else { throw NotDrawn("more than 200 statements") }
            if let at = opened {
                if line == "}" { opened = nil } else { try addMember(line, to: at) }
            } else if line == "}" {
                throw NotDrawn("`}` without an open class")
            } else if Go.hasPrefix(line, "direction ") || Go.hasPrefix(line, "direction\t") {
                let value = Go.trimSpace(Go.trimPrefix(line, "direction"))
                switch value {
                case "TB", "TD": direction = .down
                case "BT": direction = .up
                case "LR": direction = .right
                case "RL": direction = .left
                default: throw NotDrawn("unknown direction `\(value)`")
                }
            } else if let declared = captures(declaration, line) {
                let at = try index(declared[0])
                let label = Go.trimSpace(declared[1])
                if label != "" { classes[at].label = label }
                if declared[2] != "" { opened = at }
            } else if let linked = captures(relation, line) {
                guard relations.count < 120 else { throw NotDrawn("more than 120 relationships") }
                let from = try index(linked[0])
                var connector = linked[2], targetID = linked[5]
                // In `A--order` the o is part of the class name. An aggregation
                // marker before a name needs whitespace or a quoted count after it.
                if Go.hasSuffix(connector, "o"), linked[3] == "", linked[4] == "" {
                    connector.removeLast()
                    targetID = "o" + targetID
                }
                let to = try index(targetID)
                relations.append(Relation(from: from, to: to, connector: connector, fromCount: Go.trimSpace(linked[1]),
                                          toCount: Go.trimSpace(linked[4]), label: Go.trimSpace(linked[6])))
            } else if let added = captures(member, line) {
                let at = try index(added[0])
                try addMember(added[1], to: at)
            } else {
                throw NotDrawn("unsupported line `\(line)`")
            }
        }
        if let opened { throw NotDrawn("class `\(classes[opened].id)` isn't closed") }
        guard !classes.isEmpty else { throw NotDrawn("the diagram has no classes") }
        return ClassDiagram(title: parts.title, direction: direction, classes: classes, relations: relations)
    }
}
