import Foundation

// Mermaid sequence diagrams: a reviewed subset parsed. See
// `apps/cli/tui/mermaid/sequence.ard`, the reference this ports.

enum Sequence {
    static let maxParticipants = 24
    static let maxStatements = 200
    /// Text wider than this is cut short with an ellipsis.
    static let maxText = 64

    struct Participant {
        var id: String
        var label: String
        var actor: Bool
    }

    enum Kind { case message, note, open, divider, close }
    enum Head { case none, filled, open, cross }
    enum Placement { case left, right, over }

    struct Event {
        var kind: Kind
        var from = 0
        var to = 0
        var dashed = false
        var start = Head.none
        var end = Head.none
        var placement = Placement.over
        var keyword = ""
        var text = ""
        /// A message's text as written, before any number, and the number
        /// `autonumber` gives it, or empty.
        var written = ""
        var number = ""
    }

    struct Diagram {
        var title: String
        var participants: [Participant]
        var events: [Event]
        /// What the graphic draws: the source's text uncut, and its `rect`
        /// blocks, which the cells don't draw.
        var full = SequenceDiagram()
    }

    static func clean(_ value: String) -> String { cut(value, to: maxText) }

    private struct Arrow {
        let token: String
        let dashed: Bool
        let start: Head
        let end: Head
    }

    /// A message's arrow as Mermaid writes it.
    static func arrow(_ item: Event) -> String {
        arrows.last { $0.dashed == item.dashed && $0.start == item.start && $0.end == item.end }?.token ?? "->"
    }

    private static let arrows: [Arrow] = [
        Arrow(token: "<<-->>", dashed: true, start: .filled, end: .filled),
        Arrow(token: "<<->>", dashed: false, start: .filled, end: .filled),
        Arrow(token: "-->>", dashed: true, start: .none, end: .filled),
        Arrow(token: "->>", dashed: false, start: .none, end: .filled),
        Arrow(token: "--x", dashed: true, start: .none, end: .cross),
        Arrow(token: "-x", dashed: false, start: .none, end: .cross),
        Arrow(token: "--)", dashed: true, start: .none, end: .open),
        Arrow(token: "-)", dashed: false, start: .none, end: .open),
        Arrow(token: "-->", dashed: true, start: .none, end: .none),
        Arrow(token: "->", dashed: false, start: .none, end: .none),
    ]

    /// Whether id can name a participant: not empty, and free of the
    /// characters and arrow pieces that separate statement parts.
    static func validName(_ id: String) -> Bool {
        var valid = id != "" && !Go.containsAny(id, ":,;<>")
        for piece in ["->", "--", "-x", "-)"] where Go.contains(id, piece) {
            valid = false
        }
        return valid
    }

    private static func article(_ word: String) -> String {
        Go.hasPrefix(word, "a") || Go.hasPrefix(word, "o") ? "an" : "a"
    }

    private struct Parser {
        var title: String
        var participants: [Participant] = []
        var indexes: [[UInt8]: Int] = [:]
        var events: [Event] = []
        /// Open blocks, innermost last; `rect` blocks are open but not drawn.
        var blocks: [String] = []
        /// How many activations each participant has open, by participant index.
        var active: [Int: Int] = [:]
        var numbered = false
        var number = 1
        var step = 1
        var full = SequenceDiagram()

        /// The index of the participant id, declaring it on first use.
        mutating func participant(_ raw: String) throws -> Int {
            let id = Go.trimSpace(raw)
            if id == "" { throw NotDrawn("a participant needs a name") }
            if !validName(id) { throw NotDrawn("`\(id)` isn't a participant name") }
            if let index = indexes[id.bytes] { return index }
            let index = participants.count
            participants.append(Participant(id: id, label: clean(id), actor: false))
            full.participants.append(SequenceDiagram.Participant(id: id, lines: SequenceDiagram.lines(id), actor: false))
            indexes[id.bytes] = index
            return index
        }

        mutating func declare(_ rest: String, actor: Bool) throws {
            let at = Go.index(rest, " as ")
            let id = at >= 0 ? rest.slice(end: at) ?? rest : rest
            let label = at >= 0 ? clean(rest.slice(start: at + 4) ?? "") : clean(id)
            if Go.contains(rest, "@{") { throw NotDrawn("participant metadata isn't supported") }
            if Go.hasSuffix(rest, " as") || label == "" { throw NotDrawn("`\(rest)` needs a label after `as`") }
            let index = try participant(id)
            participants.put(index, Participant(id: Go.trimSpace(id), label: label, actor: actor))
            let written = at >= 0 ? rest.slice(start: at + 4) ?? "" : id
            full.participants[index] = SequenceDiagram.Participant(id: Go.trimSpace(id),
                                                                   lines: SequenceDiagram.lines(written), actor: actor)
        }

        mutating func note(_ rest: String) throws {
            let colon = Go.index(rest, ":")
            let head = Go.trimSpace(colon >= 0 ? rest.slice(end: colon) ?? rest : rest)
            let text = colon >= 0 ? clean(rest.slice(start: colon + 1) ?? "") : ""
            let lower = Go.toLower(head)
            let placement: Placement
            let names: String
            if Go.hasPrefix(lower, "left of ") {
                placement = .left
                names = head.slice(start: 8) ?? ""
            } else if Go.hasPrefix(lower, "right of ") {
                placement = .right
                names = head.slice(start: 9) ?? ""
            } else if Go.hasPrefix(lower, "over ") {
                placement = .over
                names = head.slice(start: 5) ?? ""
            } else {
                throw NotDrawn("unsupported note placement `\(head)`")
            }
            let targets = placement == .over ? Go.split(names, ",") : [names]
            if targets.count > 2 { throw NotDrawn("a note spans at most two participants") }
            let first = try participant(targets.at(0) ?? "")
            let second = try participant(targets.at(targets.count - 1) ?? "")
            events.append(Event(kind: .note, from: min(first, second), to: max(first, second),
                                placement: placement, text: text))
            let side: SequenceDiagram.Placement = switch placement {
            case .left: .left
            case .right: .right
            case .over: .over
            }
            full.steps.append(.note(SequenceDiagram.Note(
                event: events.count - 1, placement: side, from: min(first, second), to: max(first, second),
                lines: SequenceDiagram.lines(colon >= 0 ? rest.slice(start: colon + 1) ?? "" : ""))))
        }

        mutating func message(_ line: String) throws {
            // The earliest arrow separates sender from receiver.
            var found: Arrow?
            var foundAt = -1
            for arrow in arrows {
                let at = Go.index(line, arrow.token)
                if at > 0 && (foundAt < 0 || at < foundAt) {
                    found = arrow
                    foundAt = at
                }
            }
            guard let arrow = found else { throw NotDrawn("unsupported line `\(line)`") }
            let sender = line.slice(end: foundAt) ?? ""
            let rest = line.slice(start: foundAt + arrow.token.size) ?? ""
            let colon = Go.index(rest, ":")
            var receiver = Go.trimSpace(colon >= 0 ? rest.slice(end: colon) ?? rest : rest)
            // `+` activates the receiver, and `-` deactivates the sender.
            let activates = Go.hasPrefix(receiver, "+")
            let deactivates = Go.hasPrefix(receiver, "-")
            if activates || deactivates {
                receiver = receiver.slice(start: 1) ?? ""
            }
            let raw = colon >= 0 ? rest.slice(start: colon + 1) ?? "" : ""
            var text = clean(raw)
            let from = try participant(sender)
            let to = try participant(receiver)
            let written = text
            var shown = ""
            if numbered {
                shown = "\(number)"
                text = clean("\(number). \(text)")
                // Numbers wrap as the reference's Go integers do, rather than trap.
                number = number &+ step
            }
            events.append(Event(kind: .message, from: from, to: to, dashed: arrow.dashed,
                                start: arrow.start, end: arrow.end, text: text, written: written, number: shown))
            full.steps.append(.message(SequenceDiagram.Message(
                event: events.count - 1, from: from, to: to, dashed: arrow.dashed, start: .init(arrow.start),
                end: .init(arrow.end), lines: SequenceDiagram.lines(raw), number: shown == "" ? nil : shown)))
            if activates { activate(to) }
            if deactivates { try deactivate(from) }
        }

        mutating func activate(_ participant: Int) {
            active[participant, default: 0] += 1
            full.steps.append(.activate(participant))
        }

        /// Ends participant's latest activation, which must be open.
        mutating func deactivate(_ participant: Int) throws {
            let open = active[participant, default: 0]
            guard open > 0 else {
                throw NotDrawn("`\(participants[participant].id)` is deactivated while it isn't active")
            }
            active[participant] = open - 1
            full.steps.append(.deactivate(participant))
        }

        mutating func open(_ keyword: String, _ rest: String) {
            blocks.append(keyword)
            events.append(Event(kind: .open, keyword: keyword, text: clean(rest)))
            full.steps.append(.open(SequenceDiagram.Section(event: events.count - 1, keyword: keyword,
                                                            lines: SequenceDiagram.lines(rest))))
        }

        mutating func band(_ rest: String) {
            blocks.append("rect")
            full.steps.append(.band(SequenceDiagram.Color(rest)))
        }

        mutating func divider(_ keyword: String, _ rest: String, within: String) throws {
            guard blocks.last ?? "" == within else {
                throw NotDrawn("`\(keyword)` outside \(article(within)) `\(within)` block")
            }
            events.append(Event(kind: .divider, keyword: keyword, text: clean(rest)))
            full.steps.append(.divider(SequenceDiagram.Section(event: events.count - 1, keyword: keyword,
                                                               lines: SequenceDiagram.lines(rest))))
        }

        mutating func close() throws {
            guard let top = blocks.popLast() else { throw NotDrawn("`end` without an open block") }
            if top != "rect" { events.append(Event(kind: .close)) }
            full.steps.append(top == "rect" ? .bandEnd : .close)
        }

        /// `autonumber`, optionally with a start and step, or `autonumber off`.
        mutating func autonumber(_ rest: String) throws {
            let fields = Go.fields(rest)
            if rest == "off" {
                numbered = false
                return
            }
            if fields.count > 2 { throw NotDrawn("`autonumber` takes at most a start and a step") }
            let start = fields.at(0).map(Go.atoi) ?? 1
            let by = fields.at(1).map(Go.atoi) ?? 1
            guard let start, let by else { throw NotDrawn("`autonumber` takes whole numbers") }
            numbered = true
            number = start
            step = by
        }

        mutating func statement(_ line: String) throws {
            let space = Go.indexAny(line, " \t")
            let original = space >= 0 ? line.slice(end: space) ?? line : line
            // Keywords match in any case, as Mermaid's do.
            let word = Go.toLower(original)
            let rest = space >= 0 ? Go.trimSpace(line.slice(start: space + 1) ?? "") : ""
            switch word {
            case "participant": try declare(rest, actor: false)
            case "actor": try declare(rest, actor: true)
            case "note": try note(rest)
            case "loop", "alt", "opt", "par", "critical", "break": open(word, rest)
            case "rect": band(rest)
            case "else": try divider(word, rest, within: "alt")
            case "and": try divider(word, rest, within: "par")
            case "option": try divider(word, rest, within: "critical")
            case "end" where rest == "": try close()
            case "end": throw NotDrawn("unexpected text after `end`")
            case "activate": activate(try participant(rest))
            case "deactivate": try deactivate(try participant(rest))
            case "autonumber": try autonumber(rest)
            case "box", "create", "destroy", "link", "links", "properties", "details":
                throw NotDrawn("`\(word)` isn't supported")
            default:
                if word == "title" || Go.hasPrefix(word, "title:") {
                    let written = Go.trimPrefix(line.slice(start: 5) ?? "", ":")
                    title = clean(written)
                    full.title = SequenceDiagram.lines(written).joined(separator: " ")
                } else {
                    try message(line)
                }
            }
        }
    }

    /// Parses the statements after a `sequenceDiagram` header. title is the
    /// frontmatter title, which a `title` statement replaces.
    static func parse(_ lines: [String], title: String) throws -> Diagram {
        var parser = Parser(title: clean(title))
        parser.full.title = SequenceDiagram.lines(title).joined(separator: " ")
        var statements = 0
        for raw in lines {
            let line = Go.trimSpace(raw)
            if line != "" && !Go.hasPrefix(line, "%%") {
                statements += 1
                try parser.statement(line)
            }
        }
        if let unclosed = parser.blocks.last { throw NotDrawn("unclosed `\(unclosed)` block") }
        if parser.participants.isEmpty { throw NotDrawn("the diagram has no participants") }
        if parser.participants.count > maxParticipants { throw NotDrawn("more than \(maxParticipants) participants") }
        if statements > maxStatements { throw NotDrawn("more than \(maxStatements) statements") }
        return Diagram(title: parser.title, participants: parser.participants, events: parser.events, full: parser.full)
    }
}
