import CoreGraphics
import Foundation
import KitMermaid

/// A state diagram laid out as a graphic (ADR 0092): states as rounded
/// boxes, a dot for the start and a ring for the end, drawn by
/// `LayeredGraphic`.
enum StateGraphic {
    /// The radius of a state's corners.
    static let cornerRadius: CGFloat = 10

    /// The diagram drawn flowing direction, compact for a narrow column.
    static func make(_ diagram: StateDiagram, fonts: MermaidGraphic.Fonts, direction: StateDiagram.Direction,
                     compact: Bool = false, budget: LayoutBudget) throws -> MermaidGraphic {
        try LayeredGraphic.make(graph(diagram), fonts: fonts, direction: LayeredGraphic.Direction(direction),
                                compact: compact, budget: budget)
    }

    /// The diagram as a graph: its states and transitions in order, so each
    /// part's index is the parser's.
    static func graph(_ diagram: StateDiagram) -> LayeredGraphic.Graph {
        let nodes = diagram.states.enumerated().map { index, state in
            let shape: MermaidGraphic.NodeShape = switch state.kind {
            case .start: .dot
            case .end: .ring
            case .state: .box(radius: cornerRadius)
            }
            return LayeredGraphic.Node(shape: shape, lines: state.lines, part: Part(.state, index))
        }
        let edges = diagram.transitions.enumerated().map { index, transition in
            LayeredGraphic.Edge(from: transition.from, to: transition.to, lines: transition.lines,
                                part: Part(.transition, index))
        }
        let states = diagram.states.filter { $0.kind == .state }.count
        var summary = "State diagram"
        if !diagram.title.isEmpty { summary += ", \(diagram.title)" }
        summary += ", \(states) \(states == 1 ? "state" : "states"), "
            + "\(diagram.transitions.count) \(diagram.transitions.count == 1 ? "transition" : "transitions")"
        return LayeredGraphic.Graph(nodes: nodes, edges: edges, title: diagram.title, summary: summary)
    }
}

extension LayeredGraphic.Direction {
    init(_ direction: StateDiagram.Direction) {
        self = switch direction {
        case .down: .down
        case .up: .up
        case .right: .right
        case .left: .left
        }
    }
}
