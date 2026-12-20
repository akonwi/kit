import Foundation

/// The same line-oriented ER subset as the terminal's `er_diagram.ard`.
public struct ERDiagram: Equatable, Sendable {
    public enum Cardinality: Equatable, Sendable {
        case one, optionalOne, many, optionalMany
    }

    public struct Entity: Equatable, Sendable {
        public let id: String
        public fileprivate(set) var attributes: [String] = []
    }

    public struct Relationship: Equatable, Sendable {
        public let from: Int
        public let to: Int
        public let fromEnd: Cardinality
        public let toEnd: Cardinality
        public let identifying: Bool
        public let label: String
    }

    public let title: String
    public let direction: DiagramDirection
    public let entities: [Entity]
    public let relationships: [Relationship]

    private static let id = "([A-Za-z0-9_]+)"
    private static let entity = try! NSRegularExpression(pattern: "^" + id + #"[ \t]*(\{)?\z"#)
    private static let relation = try! NSRegularExpression(pattern: "^" + id
        + #"[ \t]*(\|\||\|o|\}\||\}o)[ \t]*(--|\.\.)[ \t]*(\|\||o\||\|\{|o\{)[ \t]*"#
        + id + #"[ \t]*:[ \t]*("[^"\n]*"|[^"\n]+)\z"#)
    private static let attribute = try! NSRegularExpression(pattern:
        #"^[A-Za-z][A-Za-z0-9_()\[\]-]*[ \t]+[A-Za-z][A-Za-z0-9_()\[\]-]*(?:[ \t]+(?:PK|FK|UK)(?:[ \t]*,[ \t]*(?:PK|FK|UK))*)?(?:[ \t]+"[^"\n]*")?\z"#)

    private static func captures(_ pattern: NSRegularExpression, _ line: String) -> [String]? {
        let text = line as NSString
        guard let match = pattern.firstMatch(in: line, range: NSRange(location: 0, length: text.length)) else { return nil }
        return (1..<match.numberOfRanges).map {
            let part = match.range(at: $0)
            return part.location == NSNotFound ? "" : text.substring(with: part)
        }
    }

    private static func end(_ token: String) -> Cardinality {
        switch token {
        case "||": .one
        case "|o", "o|": .optionalOne
        case "}|", "|{": .many
        default: .optionalMany  // Only matched tokens reach this function.
        }
    }

    static func parse(_ parts: Mermaid.Parts) throws -> ERDiagram {
        guard parts.header == "erDiagram" else { throw NotDrawn("unexpected text after `erDiagram`") }
        var entities: [Entity] = [], relationships: [Relationship] = [], ids: [String: Int] = [:]
        var opened: Int?, statements = 0
        var direction: DiagramDirection = .down
        func index(_ id: String) throws -> Int {
            if let at = ids[id] { return at }
            guard entities.count < 60 else { throw NotDrawn("more than 60 entities") }
            let at = entities.count
            entities.append(Entity(id: id))
            ids[id] = at
            return at
        }
        for raw in parts.body {
            let line = Go.trimSpace(raw)
            guard !line.isEmpty, !Go.hasPrefix(line, "%%") else { continue }
            statements += 1
            guard statements <= 200 else { throw NotDrawn("more than 200 statements") }
            if let at = opened {
                if line == "}" {
                    opened = nil
                } else {
                    guard captures(attribute, line) != nil else { throw NotDrawn("unsupported ER attribute `\(line)`") }
                    entities[at].attributes.append(line)
                }
            } else if line == "}" {
                throw NotDrawn("`}` without an open entity")
            } else if Go.hasPrefix(line, "direction ") || Go.hasPrefix(line, "direction\t") {
                let value = Go.trimSpace(Go.trimPrefix(line, "direction"))
                switch value {
                case "TB", "TD": direction = .down
                case "BT": direction = .up
                case "LR": direction = .right
                case "RL": direction = .left
                default: throw NotDrawn("unknown direction `\(value)`")
                }
            } else if let linked = captures(relation, line) {
                guard relationships.count < 120 else { throw NotDrawn("more than 120 relationships") }
                let from = try index(linked[0]), to = try index(linked[4])
                let label = linked[5].hasPrefix("\"") ? String(linked[5].dropFirst().dropLast()) : linked[5]
                relationships.append(Relationship(from: from, to: to, fromEnd: end(linked[1]), toEnd: end(linked[3]),
                                                  identifying: linked[2] == "--", label: label))
            } else if let declared = captures(entity, line) {
                let at = try index(declared[0])
                if !declared[1].isEmpty { opened = at }
            } else {
                throw NotDrawn("unsupported line `\(line)`")
            }
        }
        if let opened { throw NotDrawn("entity `\(entities[opened].id)` isn't closed") }
        guard !entities.isEmpty else { throw NotDrawn("the diagram has no entities") }
        return ERDiagram(title: parts.title, direction: direction, entities: entities, relationships: relationships)
    }
}
