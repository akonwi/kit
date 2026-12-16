import CoreGraphics
import Foundation
import KitMermaid

/// A flowchart laid out as a graphic (ADR 0092), drawn by `LayeredGraphic`:
/// each node in the shape its brackets name, and each edge in its stroke,
/// with its own ending.
enum FlowchartGraphic {
    /// The radius of a box's corners, and of a rounded node's.
    static let boxRadius: CGFloat = 3
    static let roundRadius: CGFloat = 12

    /// The flowchart as a graph: its nodes and edges in order, so each part's
    /// index is the parser's.
    static func graph(_ diagram: FlowchartDiagram) -> LayeredGraphic.Graph {
        let nodes = diagram.nodes.enumerated().map { index, node in
            let shape: MermaidGraphic.NodeShape = switch node.shape {
            case .box: .box(radius: boxRadius)
            case .round: .box(radius: roundRadius)
            case .stadium: .stadium
            case .circle: .circle
            case .database: .cylinder(depth: LayeredGraphic.cylinderDepth)
            case .decision: .diamond
            }
            return LayeredGraphic.Node(shape: shape, lines: node.lines, part: Part(.node, index))
        }
        let edges = diagram.edges.enumerated().map { index, edge in
            let stroke: MermaidGraphic.Stroke = switch edge.stroke {
            case .solid: .solid
            case .dotted: .dotted
            case .thick: .thick
            }
            let ending: MermaidGraphic.Ending = switch edge.head {
            case .arrow: .arrow
            case .cross: .cross
            case .circle: .circle
            case .none: .none
            }
            return LayeredGraphic.Edge(from: edge.from, to: edge.to, lines: edge.lines, part: Part(.edge, index),
                                       stroke: stroke, ending: ending)
        }
        var summary = "Flowchart"
        if !diagram.title.isEmpty { summary += ", \(diagram.title)" }
        summary += ", \(diagram.nodes.count) \(diagram.nodes.count == 1 ? "node" : "nodes"), "
            + "\(diagram.edges.count) \(diagram.edges.count == 1 ? "edge" : "edges")"
        return LayeredGraphic.Graph(nodes: nodes, edges: edges, title: diagram.title, summary: summary)
    }
}

extension LayeredGraphic {
    /// A diagram as the graph it's drawn from.
    static func graph(_ diagram: GraphDiagram) -> Graph {
        switch diagram {
        case .state(let state): StateGraphic.graph(state)
        case .flowchart(let flowchart): FlowchartGraphic.graph(flowchart)
        }
    }
}
