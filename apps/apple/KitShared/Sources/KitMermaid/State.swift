import Foundation

// Mermaid state diagrams, ported from the reference in
// `apps/cli/tui/mermaid/state.ard` and held to the fixtures in
// `testdata/mermaid`: the parser accepts the reference's reviewed subset
// and rejects everything else with the same reason. The Apple clients lay
// the diagram out as a graphic (ADR 0092); `render` draws it in cells as
// the terminal does.
//
// The subset: states, `[*]` as the start and the end, transitions with
// optional text (`<br/>` breaks it), `state "Text" as Id`, `Id : text`,
// composite states (`state Id {` … `}`, nested, each with its own `[*]` and
// `direction`, and concurrent regions split by `--`, each with its own
// `[*]`), `direction`, notes left or right of a state, `state Id
// <<choice>>`, `<<fork>>` and `<<join>>`, and `%%` comments. A state is in
// the composite state, and the region, whose block first names it. Floating
// notes, notes over or on composite states or on forks and joins, other
// stereotypes, `--` outside a composite state, empty regions, transitions
// between two regions of a state, and styling are refused.

/// A state diagram: its states and the transitions between them.
public struct StateDiagram: Equatable, Sendable {
    /// The way transitions flow, from the diagram's `direction`.
    public typealias Direction = DiagramDirection

    public enum Kind: Equatable, Sendable {
        case state
        /// `[*]` where a transition leaves it.
        case start
        /// `[*]` where a transition enters it.
        case end
        /// `state Id <<choice>>`, where transitions branch.
        case choice
        /// `state Id <<fork>>`, where a transition splits into several.
        case fork
        /// `state Id <<join>>`, where several transitions meet as one.
        case join

        /// The stereotype it's declared with, or "" for a state or `[*]`.
        public var name: String {
            switch self {
            case .choice: "choice"
            case .fork: "fork"
            case .join: "join"
            case .state, .start, .end: ""
            }
        }
    }

    public struct State: Equatable, Sendable {
        /// The name the source uses for it, `[*]` for the start and end.
        public let id: String
        /// The text drawn in it, a line for each `<br/>`; empty for the start
        /// and end. A composite state's is its title.
        public internal(set) var lines: [String]
        public internal(set) var kind: Kind
        /// The composite state it is in, which comes before it, if any. A
        /// `[*]` is the start or end of the composite state it's in, or of
        /// the diagram.
        public let parent: Int?
        /// Which of its parent's concurrent regions it is in, from 0; a `[*]`
        /// is the start or end of that region.
        public let region: Int
        /// How many concurrent regions a composite state's block has, `--`
        /// dividing them: 1 for none.
        public internal(set) var regions = 1
        /// Whether it is a composite state, holding the states whose parent
        /// it is.
        public internal(set) var composite = false
        /// The way a composite state's transitions flow, when its block
        /// names one with `direction`.
        public internal(set) var direction: Direction?

        /// The text on one line, as the model reads it.
        public var text: String { lines.joined(separator: " ") }
    }

    /// Which side of its state a note is on, as the diagram flows down;
    /// flowing across, left is above and right below.
    public enum Side: String, Equatable, Sendable {
        case left, right
    }

    public struct Note: Equatable, Sendable {
        /// The index of the state it's beside.
        public let state: Int
        public let side: Side
        /// Its text, a line for each line of a block or `<br/>`.
        public internal(set) var lines: [String]

        public var text: String { lines.joined(separator: " ") }
    }

    public struct Transition: Equatable, Sendable {
        /// Indexes of the states it leaves and enters.
        public let from: Int
        public let to: Int
        /// Its text, a line for each `<br/>`, or none.
        public let lines: [String]

        public var text: String { lines.joined(separator: " ") }
    }

    /// The header naming the diagram, as the source writes it.
    public internal(set) var header = "stateDiagram-v2"
    public internal(set) var title = ""
    public internal(set) var direction: Direction = .down
    /// States in the order the source first names them. A state's index is
    /// its part's index.
    public internal(set) var states: [State] = []
    /// Transitions in source order. A transition's index is its part's
    /// index.
    public internal(set) var transitions: [Transition] = []
    /// Notes in source order. A note's index is its part's index.
    public internal(set) var notes: [Note] = []

    static let maxStates = 60
    static let maxComposites = 20
    static let maxNotes = 20
    static let maxTransitions = 120
    static let maxStatements = 200
    /// The most characters of text in one state, transition, or title.
    static let maxText = 200

    /// Whether a diagram's header statement names a state diagram.
    static func names(_ header: String) -> Bool {
        let kind = Mermaid.firstWord(header)
        return kind == "stateDiagram" || kind == "stateDiagram-v2"
    }

    /// The state diagram source holds, why it can't be drawn, or nil when
    /// the source isn't a state diagram.
    public static func read(_ source: String) -> Result<StateDiagram, NotDrawn>? {
        if source.size > Mermaid.maxSource {
            // Only a state diagram's header claims it; a source this large
            // isn't read far enough to know, so other paths explain it.
            return nil
        }
        let parts = Mermaid.read(source)
        guard parts.failure == "", names(parts.header) else { return nil }
        do {
            return .success(try parse(header: parts.header, lines: parts.body, title: parts.title))
        } catch let notDrawn as NotDrawn {
            return .failure(notDrawn)
        } catch {
            return .failure(NotDrawn(String(describing: error)))
        }
    }

    /// The diagram under a state diagram's header, or why it isn't drawn.
    static func parse(header: String, lines: [String], title: String) throws -> StateDiagram {
        let kind = Mermaid.firstWord(header)
        guard header == kind else { throw NotDrawn("unexpected text after `\(kind)`") }
        var parser = Parser()
        parser.diagram.header = kind
        parser.diagram.title = try text(title).joined(separator: " ")
        var statements = 0
        for raw in lines {
            let line = Go.trimSpace(raw)
            if line == "" || Go.hasPrefix(line, "%%") { continue }
            statements += 1
            if statements > maxStatements { throw NotDrawn("more than \(maxStatements) statements") }
            try parser.statement(line)
        }
        if let open = parser.noting {
            throw NotDrawn("the note \(open.side.rawValue) of `\(parser.diagram.states[open.state].id)` isn't closed")
        }
        if let open = parser.blocks.last {
            throw NotDrawn("composite state `\(parser.diagram.states[open].id)` isn't closed")
        }
        if parser.diagram.states.isEmpty { throw NotDrawn("the diagram has no states") }
        // Concurrent regions run side by side; no transition joins two of
        // them.
        for transition in parser.diagram.transitions {
            if let split = parted(parser.diagram.states, transition.from, transition.to) {
                let states = parser.diagram.states
                throw NotDrawn("`\(states[transition.from].id) --> \(states[transition.to].id)` joins two regions of "
                    + "`\(states[split].id)`")
            }
        }
        for note in parser.diagram.notes {
            let beside = parser.diagram.states[note.state]
            if beside.composite { throw NotDrawn("notes on composite states aren't drawn yet") }
            if beside.kind == .fork || beside.kind == .join {
                throw NotDrawn("notes on `<<\(beside.kind.name)>>` states aren't drawn yet")
            }
        }
        return parser.diagram
    }

    /// The composite state whose different regions a and b are in, innermost
    /// first along a's composite states, if any.
    static func parted(_ states: [State], _ a: Int, _ b: Int) -> Int? {
        var at: Int? = a
        while let one = at {
            var other: Int? = b
            while let two = other {
                if let parent = states[one].parent, parent == states[two].parent,
                   states[one].region != states[two].region {
                    return parent
                }
                other = states[two].parent
            }
            at = states[one].parent
        }
        return nil
    }

    /// value's lines: broken at each `<br/>`, trimmed, without empty ones.
    static func text(_ value: String) throws -> [String] {
        // Counted in Unicode scalars, as the reference counts runes.
        if Go.trimSpace(value).unicodeScalars.count > maxText {
            throw NotDrawn("text is longer than \(maxText) characters")
        }
        var broken = Go.replaceAll(value, "\t", " ")
        for brk in ["<br/>", "<br />", "<br>", "<BR>", "<BR/>", "<BR />"] {
            broken = Go.replaceAll(broken, brk, "\n")
        }
        return Go.split(broken, "\n").map(Go.trimSpace).filter { $0 != "" }
    }

    /// Whether id can name a state: letters and numbers, as Unicode
    /// categorizes them, `_`, `-` and `.`, not starting with `-` or `.`.
    static func validName(_ id: String) -> Bool {
        guard !id.isEmpty, !Go.hasPrefix(id, "-"), !Go.hasPrefix(id, ".") else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                true
            default:
                scalar == "_" || scalar == "-" || scalar == "."
            }
        }
    }

    /// The glyphs the start and the end are drawn with in cells.
    static let startGlyph = "●"
    static let endGlyph = "◉"
    static let choiceGlyph = Layers.choiceGlyph

    /// Draws the statements under a state diagram's header in cells, as the
    /// terminal does: each state a rounded box, the start and the end a
    /// rounded box around a dot and a ringed dot, and each transition an
    /// arrow with its text, cut as a flowchart's is. Composite states are
    /// drawn as a flowchart's subgraphs are, in sections: each one a box in
    /// the drawing that holds it, then drawn on its own beneath, under its
    /// title.
    static func render(header: String, lines: [String], title: String) throws -> Canvas {
        let diagram = try parse(header: header, lines: lines, title: title)
        let nodes = diagram.states.map { state in
            let shown = switch state.kind {
            case .start: startGlyph
            case .end: endGlyph
            case .choice: choiceGlyph
            case .fork, .join: ""
            case .state: Flowchart.clean(state.text)
            }
            let shape: Layers.Shape = switch state.kind {
            case .choice: .decision
            case .fork, .join: .bar
            default: .round
            }
            return Layers.Node(id: state.id, text: shown, shape: shape)
        }
        let edges = diagram.transitions.map { transition in
            Layers.Edge(from: transition.from, to: transition.to, stroke: .solid, head: .arrow,
                        label: Flowchart.clean(transition.text))
        }
        let notes = diagram.notes.enumerated().map { at, note in
            Layers.Note(node: note.state, before: note.side == .left,
                        text: Flowchart.clean(note.lines.joined(separator: " ")), index: at)
        }
        var drawing: Canvas
        let composites = diagram.states.indices.filter { diagram.states[$0].composite }
        if composites.isEmpty {
            drawing = try Layers.draw(Layers.Graph(nodes: nodes, edges: edges, notes: notes), title: Flowchart.clean(diagram.title),
                                      flow: layersFlow(diagram.direction))
        } else {
            // A composite state stands for its subgraph, as a node naming a
            // subgraph does in a flowchart; the states in it are its members.
            var groupOf = [Int](repeating: -1, count: diagram.states.count)
            for (group, state) in composites.enumerated() { groupOf[state] = group }
            // A composite state divided into concurrent regions holds a
            // group for each, after every composite state's, which holds its
            // states.
            var firstRegion: [Int] = []
            var next = composites.count
            for index in composites {
                firstRegion.append(next)
                if diagram.states[index].regions > 1 { next += diagram.states[index].regions }
            }
            func holder(_ state: State) -> Int {
                guard let parent = state.parent else { return -1 }
                return diagram.states[parent].regions > 1 ? firstRegion[groupOf[parent]] + state.region : groupOf[parent]
            }
            var groups = composites.map { index in
                let state = diagram.states[index]
                return Flowchart.Group(id: state.id, title: Flowchart.clean(state.text), text: state.text,
                                       parent: holder(state), flow: state.direction.map(layersFlow))
            }
            for (group, index) in composites.enumerated() where diagram.states[index].regions > 1 {
                let state = diagram.states[index]
                for _ in 0..<state.regions {
                    groups.append(Flowchart.Group(id: state.id, title: Flowchart.clean(state.text), text: state.text,
                                                  parent: group, flow: nil, region: true))
                }
            }
            let chart = Flowchart.Chart(nodes: nodes, edges: edges, flow: layersFlow(diagram.direction),
                                        groups: groups, member: diagram.states.map(holder),
                                        alias: groupOf, texts: diagram.states.map(\.text),
                                        labels: diagram.transitions.map(\.text), notes: notes)
            // A transition naming a composite state is drawn only where its
            // box is; inside, its own start and end show where it's entered
            // and left.
            drawing = try Flowchart.sections(chart, title: Flowchart.clean(diagram.title), grouping: Flowchart.Grouping(
                group: "composite state",
                tooMuch: "the composite states repeat too many states and transitions to draw",
                whole: "diagram", allOf: false))
            // A subgraph's box and heading stand for its composite state.
            drawing.regions = drawing.regions.map { region in
                guard region.target == .subgraph else { return region }
                return Region(target: .node, index: composites[region.index], x0: region.x0, y0: region.y0,
                              x1: region.x1, y1: region.y1, line: region.line)
            }
        }
        drawing.regions = drawing.regions.compactMap { region in
            let target: Target
            switch region.target {
            case .node: target = .state
            case .edge: target = .transition
            case .note: target = .note
            default: return nil
            }
            return Region(target: target, index: region.index, x0: region.x0, y0: region.y0, x1: region.x1,
                          y1: region.y1, line: region.line)
        }
        return drawing
    }

    /// The layout's flow for a diagram's direction.
    private static func layersFlow(_ direction: Direction) -> Layers.Flow {
        switch direction {
        case .down: .down
        case .up: .up
        case .right: .right
        case .left: .left
        }
    }

    private struct Parser {
        var diagram = StateDiagram()
        /// Each state's index by id.
        var named: [String: Int] = [:]
        /// Whether a state's text came from the source rather than its id.
        var described: [Bool] = []
        /// The start and end of the diagram, under -1, and of each
        /// composite state, under its index.
        var starts: [String: Int] = [:]
        var ends: [String: Int] = [:]
        /// The composite states whose blocks are open, innermost last.
        var blocks: [Int] = []
        var composites = 0
        /// The note whose block is open, if any, and the lines read into it.
        var noting: Note?
        var noted: [String] = []

        mutating func statement(_ line: String) throws {
            let word = Mermaid.firstWord(line)
            if noting != nil { return try noteLine(line) }
            // A note's text may hold `-->`.
            if word == "note" { return try note(Go.trimSpace(Go.trimPrefix(line, word)), line) }
            if Go.contains(line, "-->") { return try transition(line) }
            switch word {
            case "direction": return try direction(Go.trimSpace(Go.trimPrefix(line, word)), line)
            case "state": return try declaration(Go.trimSpace(Go.trimPrefix(line, word)), line)
            case "--":
                guard line == "--" else { throw NotDrawn("unsupported line `\(line)`") }
                return try divide()
            case "}":
                guard line == "}" else { throw NotDrawn("unsupported line `\(line)`") }
                guard let open = blocks.last else { throw NotDrawn("`}` closes no composite state") }
                let found = diagram.states[open]
                if found.regions > 1 && !filled(open) {
                    throw NotDrawn("region \(found.regions) of `\(found.id)` holds no states")
                }
                blocks.removeLast()
                return
            case "classDef", "class", "style", "click", "accTitle", "accDescr", "accTitle:", "accDescr:":
                throw NotDrawn("`\(Go.trimSuffix(word, ":"))` isn't supported")
            default: break
            }
            if Go.contains(line, "<<") { throw stereotype(line) }
            if Go.contains(line, ":::") { throw NotDrawn("`:::` classes aren't supported") }
            let colon = Go.index(line, ":")
            if colon >= 0 {
                let id = Go.trimSpace(line.slice(end: colon) ?? "")
                guard StateDiagram.validName(id) else { throw NotDrawn("`\(id)` isn't a state name") }
                let lines = try StateDiagram.text(line.slice(start: colon + 1) ?? "")
                let index = try state(id)
                let kind = diagram.states[index].kind.name
                if kind != "" { throw NotDrawn("`<<\(kind)>>` states have no text") }
                if described[index] {
                    diagram.states[index].lines += lines
                } else if !lines.isEmpty {
                    diagram.states[index].lines = lines
                    described[index] = true
                }
                return
            }
            guard StateDiagram.validName(line) else { throw NotDrawn("unsupported line `\(line)`") }
            _ = try state(line)
        }

        /// `note left of Id : text`, or `note right of Id` opening a block
        /// that `end note` closes.
        private mutating func note(_ rest: String, _ line: String) throws {
            if Go.hasPrefix(rest, "\"") { throw NotDrawn("floating notes aren't drawn yet") }
            let side: Side
            if Go.hasPrefix(rest, "left of ") {
                side = .left
            } else if Go.hasPrefix(rest, "right of ") {
                side = .right
            } else {
                throw NotDrawn("unsupported line `\(line)`")
            }
            let after = Go.trimSpace(rest.slice(start: Go.index(rest, " of ") + 4) ?? "")
            let colon = Go.index(after, ":")
            let id = colon >= 0 ? Go.trimSpace(after.slice(end: colon) ?? "") : after
            guard StateDiagram.validName(id) else { throw NotDrawn("`\(id)` isn't a state name") }
            let index = try state(id)
            if diagram.notes.count >= StateDiagram.maxNotes {
                throw NotDrawn("more than \(StateDiagram.maxNotes) notes")
            }
            if diagram.notes.contains(where: { $0.state == index && $0.side == side }) {
                throw NotDrawn("`\(id)` has more than one note on its \(side.rawValue)")
            }
            if colon >= 0 {
                diagram.notes.append(Note(state: index, side: side,
                                          lines: try StateDiagram.text(after.slice(start: colon + 1) ?? "")))
            } else {
                noting = Note(state: index, side: side, lines: [])
                noted = []
            }
        }

        /// A line of an open note's block, or the `end note` closing it.
        private mutating func noteLine(_ line: String) throws {
            guard line == "end note", var note = noting else {
                noted.append(line)
                return
            }
            note.lines = try StateDiagram.text(noted.joined(separator: "\n"))
            diagram.notes.append(note)
            noting = nil
        }

        private mutating func transition(_ line: String) throws {
            let arrow = Go.index(line, "-->")
            let left = Go.trimSpace(line.slice(end: arrow) ?? "")
            var right = line.slice(start: arrow + 3) ?? ""
            var label: [String] = []
            let colon = Go.index(right, ":")
            if colon >= 0 {
                label = try StateDiagram.text(right.slice(start: colon + 1) ?? "")
                right = right.slice(end: colon) ?? ""
            }
            right = Go.trimSpace(right)
            if Go.contains(right, "-->") { throw NotDrawn("one transition per line: `\(line)`") }
            if left == "" || right == "" { throw NotDrawn("unsupported line `\(line)`") }
            for side in [left, right] where side != "[*]" {
                if Go.contains(side, "<<") { throw stereotype(side) }
                if Go.contains(side, ":::") { throw NotDrawn("`:::` classes aren't supported") }
                guard StateDiagram.validName(side) else { throw NotDrawn("`\(side)` isn't a state name") }
            }
            let from = try left == "[*]" ? pseudostate(start: true) : state(left)
            let to = try right == "[*]" ? pseudostate(start: false) : state(right)
            if diagram.transitions.count >= StateDiagram.maxTransitions {
                throw NotDrawn("more than \(StateDiagram.maxTransitions) transitions")
            }
            diagram.transitions.append(Transition(from: from, to: to, lines: label))
        }

        /// Sets the direction of the innermost open composite state, or of
        /// the diagram.
        private mutating func direction(_ value: String, _ line: String) throws {
            let direction: Direction
            switch value {
            case "TB", "TD": direction = .down
            case "BT": direction = .up
            case "LR": direction = .right
            case "RL": direction = .left
            case "": throw NotDrawn("unsupported line `\(line)`")
            default: throw NotDrawn("unknown direction `\(value)`")
            }
            if let open = blocks.last {
                diagram.states[open].direction = direction
            } else {
                diagram.direction = direction
            }
        }

        /// `state Id`, or `state "Text" as Id`, either opening the state's
        /// block when it ends in `{`.
        private mutating func declaration(_ declared: String, _ line: String) throws {
            var rest = declared
            let opens = Go.hasSuffix(rest, "{")
            if opens { rest = Go.trimSpace(Go.trimSuffix(rest, "{")) }
            if Go.contains(rest, "{") || Go.contains(rest, "}") { throw NotDrawn("unsupported line `\(line)`") }
            if Go.contains(rest, "<<") {
                if opens { throw NotDrawn("a `\(Self.stereotypeOf(rest))` state can't hold states") }
                return try stereotyped(rest, line)
            }
            guard Go.hasPrefix(rest, "\"") else {
                guard StateDiagram.validName(rest) else { throw NotDrawn("`\(rest)` isn't a state name") }
                let index = try state(rest)
                if opens { try open(index) }
                return
            }
            let quoted = rest.slice(start: 1) ?? ""
            let close = Go.index(quoted, "\"")
            if close < 0 { throw NotDrawn("unclosed `\"` in `\(line)`") }
            let lines = try StateDiagram.text(quoted.slice(end: close) ?? "")
            let after = Go.trimSpace(quoted.slice(start: close + 1) ?? "")
            guard Go.hasPrefix(after, "as ") else { throw NotDrawn("`state \"…\"` needs `as` and a name") }
            let id = Go.trimSpace(Go.trimPrefix(after, "as "))
            guard StateDiagram.validName(id) else { throw NotDrawn("`\(id)` isn't a state name") }
            let index = try state(id)
            let kind = diagram.states[index].kind.name
            if kind != "" { throw NotDrawn("`<<\(kind)>>` states have no text") }
            if !lines.isEmpty {
                diagram.states[index].lines = lines
                described[index] = true
            }
            if opens { try open(index) }
        }

        /// Opens a block of the state at index, making it composite.
        private mutating func open(_ index: Int) throws {
            let kind = diagram.states[index].kind.name
            if kind != "" { throw NotDrawn("a `<<\(kind)>>` state can't hold states") }
            if !diagram.states[index].composite {
                if composites >= StateDiagram.maxComposites {
                    throw NotDrawn("more than \(StateDiagram.maxComposites) composite states")
                }
                composites += 1
                diagram.states[index].composite = true
            }
            blocks.append(index)
        }

        /// The stereotype text names: `<<…>>` from its first `<<`.
        static func stereotypeOf(_ text: String) -> String {
            let rest = text.slice(start: Go.index(text, "<<")) ?? ""
            let close = Go.index(rest, ">>")
            return close >= 0 ? rest.slice(end: close + 2) ?? rest : rest
        }

        /// Why text with a stereotype isn't read: one that isn't drawn, or
        /// one written anywhere but its state's declaration.
        private func stereotype(_ text: String) -> NotDrawn {
            let name = Self.stereotypeOf(text)
            switch name {
            case "<<choice>>", "<<fork>>", "<<join>>": return NotDrawn("declare `\(name)` states with `state Id \(name)`")
            default: return NotDrawn("`\(name)` states aren't drawn yet")
            }
        }

        /// `Id <<choice>>`, `Id <<fork>>` or `Id <<join>>` after `state`.
        private mutating func stereotyped(_ declared: String, _ line: String) throws {
            let open = Go.index(declared, "<<")
            let id = Go.trimSpace(declared.slice(end: open) ?? "")
            let written = Go.trimSpace(declared.slice(start: open) ?? "")
            let name = Self.stereotypeOf(declared)
            let kind: Kind
            switch name {
            case "<<choice>>": kind = .choice
            case "<<fork>>": kind = .fork
            case "<<join>>": kind = .join
            default: throw NotDrawn("`\(name)` states aren't drawn yet")
            }
            guard written == name, StateDiagram.validName(id) else { throw NotDrawn("unsupported line `\(line)`") }
            let index = try state(id)
            let found = diagram.states[index]
            if found.composite { throw NotDrawn("a `\(name)` state can't hold states") }
            guard found.kind == .state || found.kind == kind else {
                throw NotDrawn("`\(id)` is already a `<<\(found.kind.name)>>` state")
            }
            if described[index] { throw NotDrawn("`\(name)` states have no text") }
            diagram.states[index].kind = kind
        }

        /// The index of the state named id, adding it to the innermost open
        /// composite state when it's new.
        private mutating func state(_ id: String) throws -> Int {
            if let index = named[id] { return index }
            return try add(State(id: id, lines: [id], kind: .state, parent: blocks.last, region: region), name: id)
        }

        /// The start or end of the innermost open composite state, or of the
        /// diagram.
        /// The region of the innermost open composite state that statements
        /// are in, or 0.
        var region: Int { blocks.last.map { diagram.states[$0].regions - 1 } ?? 0 }

        /// Whether the region of the composite state at index that
        /// statements are in holds a state.
        func filled(_ index: Int) -> Bool {
            let region = diagram.states[index].regions - 1
            return diagram.states.contains { $0.parent == index && $0.region == region }
        }

        /// `--`: a new concurrent region of the innermost open composite
        /// state, after one that holds a state.
        private mutating func divide() throws {
            guard let open = blocks.last else { throw NotDrawn("concurrent regions belong in a composite state") }
            let found = diagram.states[open]
            if !filled(open) { throw NotDrawn("region \(found.regions) of `\(found.id)` holds no states") }
            diagram.states[open].regions += 1
        }

        private mutating func pseudostate(start: Bool) throws -> Int {
            let key = "\(blocks.last ?? -1):\(region)"
            if let index = start ? starts[key] : ends[key] { return index }
            let index = try add(State(id: "[*]", lines: [], kind: start ? .start : .end, parent: blocks.last,
                                      region: region),
                                name: nil)
            if start { starts[key] = index } else { ends[key] = index }
            return index
        }

        private mutating func add(_ state: State, name: String?) throws -> Int {
            if diagram.states.count >= StateDiagram.maxStates { throw NotDrawn("more than \(StateDiagram.maxStates) states") }
            diagram.states.append(state)
            described.append(false)
            if let name { named[name] = diagram.states.count - 1 }
            return diagram.states.count - 1
        }
    }
}
