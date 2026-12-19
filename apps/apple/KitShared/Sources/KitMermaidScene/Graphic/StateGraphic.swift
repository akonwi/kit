import CoreGraphics
import Foundation
import KitMermaid

/// A state diagram laid out as a graphic (ADR 0092): states as rounded
/// boxes, a dot for the start and a ring for the end, a small diamond for a
/// choice and a bar across the flow for a fork or a join, composite states
/// as frames around what they hold, and notes beside their states, drawn
/// by `LayeredGraphic`.
enum StateGraphic {
    /// The radius of a state's corners.
    static let cornerRadius: CGFloat = 10

    /// The diagram drawn flowing direction, compact for a narrow column.
    static func make(_ diagram: StateDiagram, fonts: MermaidGraphic.Fonts, direction: StateDiagram.Direction,
                     compact: Bool = false, budget: LayoutBudget) throws -> MermaidGraphic {
        try LayeredGraphic.make(graph(diagram), fonts: fonts, direction: LayeredGraphic.Direction(direction),
                                compact: compact, budget: budget)
    }

    /// The diagram as a graph: its states and transitions, each named by
    /// its part, so each part's index is the parser's. A composite state is
    /// a group, after the ones holding it, and transitions naming it end on
    /// its frame.
    static func graph(_ diagram: StateDiagram) -> LayeredGraphic.Graph {
        let states = diagram.states
        // Composite states outermost first, so each group comes after the
        // one it's in.
        func depth(_ index: Int) -> Int {
            var depth = 0
            var at = states[index].parent
            while let parent = at {
                depth += 1
                at = states[parent].parent
            }
            return depth
        }
        let composites = states.indices.filter { states[$0].composite }
            .sorted { (depth($0), $0) < (depth($1), $1) }
        var group: [Int: Int] = [:]
        for (at, index) in composites.enumerated() { group[index] = at }
        let drawn = states.indices.filter { !states[$0].composite }
        // Where each state is in the graph: a node, or a group past the
        // nodes.
        var vertex = [Int](repeating: 0, count: states.count)
        for (at, index) in drawn.enumerated() { vertex[index] = at }
        for (index, at) in group { vertex[index] = drawn.count + at }

        let nodes = drawn.map { index in
            let state = states[index]
            let shape: MermaidGraphic.NodeShape = switch state.kind {
            case .start: .dot
            case .end: .ring
            case .choice: .diamond
            case .fork, .join: .bar
            case .state: .box(radius: cornerRadius)
            }
            return LayeredGraphic.Node(shape: shape, lines: state.kind == .state ? state.lines : [], part: Part(.state, index),
                                       group: state.parent.flatMap { group[$0] })
        }
        let groups = composites.map { index in
            let state = states[index]
            return LayeredGraphic.Group(lines: state.lines, part: Part(.state, index),
                                        parent: state.parent.flatMap { group[$0] },
                                        direction: state.direction.map { LayeredGraphic.Direction($0) })
        }
        let edges = diagram.transitions.enumerated().map { index, transition in
            LayeredGraphic.Edge(from: vertex[transition.from], to: vertex[transition.to], lines: transition.lines,
                                part: Part(.transition, index))
        }
        // Notes on composite states aren't read, so each is on a node.
        let notes = diagram.notes.enumerated().map { index, note in
            LayeredGraphic.Note(node: vertex[note.state], before: note.side == .left, lines: note.lines,
                                part: Part(.note, index))
        }
        // Choices, forks and joins are states; `[*]` isn't.
        let named = states.filter { $0.kind != .start && $0.kind != .end }.count
        var summary = "State diagram"
        if !diagram.title.isEmpty { summary += ", \(diagram.title)" }
        summary += ", \(named) \(named == 1 ? "state" : "states")"
        if !groups.isEmpty { summary += ", \(groups.count) of them composite" }
        summary += ", \(diagram.transitions.count) \(diagram.transitions.count == 1 ? "transition" : "transitions")"
        if !notes.isEmpty { summary += ", \(notes.count) \(notes.count == 1 ? "note" : "notes")" }
        return LayeredGraphic.Graph(nodes: nodes, edges: edges, groups: groups, notes: notes, title: diagram.title,
                                    summary: summary,
                                    inward: "a transition joins a composite state to a state it holds")
    }
}

extension LayeredGraphic.Direction {
    init(_ direction: DiagramDirection) {
        self = switch direction {
        case .down: .down
        case .up: .up
        case .right: .right
        case .left: .left
        }
    }
}
