import Foundation

// What the apps call a part of a diagram: its kind and the words drawn on
// it. The model gets the part as the source writes it, from `summary`.

extension DiagramAnnotationText {
    /// A part as a person reads it, such as `State · Sending` or
    /// `Edge · Save → Done`.
    public static func name(_ source: String, _ part: Part) throws -> String {
        let (kind, text) = try named(source, part)
        return text.isEmpty ? kind : "\(kind) · \(text)"
    }

    /// The words on a part, such as `Sending`, or its kind when it has none.
    public static func words(_ source: String, _ part: Part) throws -> String {
        let (kind, text) = try named(source, part)
        return text.isEmpty ? kind : text
    }

    private static func named(_ source: String, _ part: Part) throws -> (kind: String, text: String) {
        // Refuses a part the diagram doesn't have, so the indexes below hold.
        _ = try describe(source, part)
        let parts = Mermaid.read(source)
        let index = part.index
        let named: (kind: String, text: String)
        switch Mermaid.firstWord(parts.header) {
        case _ where StateDiagram.names(parts.header):
            let diagram = try StateDiagram.parse(header: parts.header, lines: parts.body, title: parts.title)
            named = stateName(diagram, part)
        case "sequenceDiagram":
            named = sequenceName(try Sequence.parse(parts.body, title: parts.title), part)
        case "erDiagram":
            let diagram = try ERDiagram.parse(parts)
            if part.target == .node {
                named = ("Entity", diagram.entities[index].id)
            } else {
                let found = diagram.relationships[index]
                named = ("Relationship", "\(diagram.entities[found.from].id) – \(diagram.entities[found.to].id)")
            }
        case "classDiagram":
            let diagram = try ClassDiagram.parse(parts)
            let label = { (at: Int) in shown(diagram.classes[at].label, else: diagram.classes[at].id) }
            if part.target == .node {
                named = ("Class", label(index))
            } else {
                let found = diagram.relations[index]
                named = ("Relationship", "\(label(found.from)) – \(label(found.to))")
            }
        case "mindmap": named = ("Node", try MindmapDiagram.parse(parts).nodes[index].label)
        case "pie": named = ("Slice", try PieDiagram.parse(parts).slices[index].label)
        case "gantt":
            let task = try GanttDiagram.parse(parts).tasks[index]
            named = (task.milestone ? "Milestone" : "Task", task.label)
        case "timeline":
            let diagram = try TimelineDiagram.parse(parts)
            named = part.target == .node ? ("Period", diagram.periods[index].label) : ("Event", diagram.events[index].text)
        default:
            named = flowchartName(try Flowchart.parse(header: parts.header, lines: parts.body), part)
        }
        return (named.kind, oneLine(named.text))
    }

    private static func flowchartName(_ chart: Flowchart.Chart, _ part: Part) -> (String, String) {
        let group = { (at: Int) in shown(chart.groups[at].text, else: chart.groups[at].id) }
        // A subgraph's id stands for it at an edge's end.
        let end = { (node: Int) in
            let alias = chart.alias.at(node) ?? -1
            return alias >= 0 ? group(alias) : shown(chart.texts[node], else: chart.nodes[node].id)
        }
        switch part.target {
        case .subgraph: return ("Group", group(part.index))
        case .edge:
            let edge = chart.edges[part.index]
            let arrow = edge.tail == .arrow ? "↔" : edge.head == .none ? "–" : "→"
            return ("Edge", "\(end(edge.from)) \(arrow) \(end(edge.to))")
        default: return ("Node", end(part.index))
        }
    }

    private static func sequenceName(_ diagram: Sequence.Diagram, _ part: Part) -> (String, String) {
        let participant = { (at: Int) in shown(diagram.participants[at].label, else: diagram.participants[at].id) }
        if part.target == .participant {
            return (diagram.participants[part.index].actor ? "Actor" : "Participant", participant(part.index))
        }
        let event = diagram.events[part.index]
        switch part.target {
        case .message:
            return ("Message", shown(event.written, else: "\(participant(event.from)) → \(participant(event.to))"))
        case .note: return ("Note", event.text)
        default: return ("Block", "\(event.keyword) \(event.text)")
        }
    }

    private static func stateName(_ diagram: StateDiagram, _ part: Part) -> (String, String) {
        func name(_ at: Int) -> (kind: String, text: String) {
            let state = diagram.states[at]
            return switch state.kind {
            case .start: ("Start", "")
            case .end: ("End", "")
            case .state: ("State", shown(state.text, else: state.id))
            case .choice, .fork, .join: (state.kind.name.capitalized, state.id)
            }
        }
        switch part.target {
        case .transition:
            let found = diagram.transitions[part.index]
            let from = name(found.from), to = name(found.to)
            return ("Transition", "\(shown(from.text, else: from.kind)) → \(shown(to.text, else: to.kind))")
        case .note: return ("Note", diagram.notes[part.index].text)
        default: return name(part.index)
        }
    }

    /// The text drawn, or the id when a label is blank.
    private static func shown(_ text: String, else id: String) -> String {
        let line = oneLine(text)
        return line.isEmpty ? id : line
    }

    private static func oneLine(_ text: String) -> String {
        FlowchartDiagram.lines(text).joined(separator: " ")
    }
}
