import CoreGraphics
import KitMermaid

/// A mindmap drawn as a downward layered tree with arrowless branches.
enum MindmapGraphic {
    static func graph(_ diagram: MindmapDiagram) -> LayeredGraphic.Graph {
        let nodes = diagram.nodes.enumerated().map { index, node in
            let shape: MermaidGraphic.NodeShape = switch node.shape {
            case .plain: .box(radius: FlowchartGraphic.boxRadius)
            case .box: .box(radius: FlowchartGraphic.boxRadius)
            case .round: .box(radius: FlowchartGraphic.roundRadius)
            case .circle: .circle
            }
            return LayeredGraphic.Node(shape: shape, lines: [node.label], part: Part(.node, index))
        }
        let edges = diagram.nodes.enumerated().compactMap { index, node -> LayeredGraphic.Edge? in
            guard let parent = node.parent else { return nil }
            return LayeredGraphic.Edge(from: parent, to: index, lines: [], part: Part(.edge, index - 1),
                                       stroke: .solid, ending: .none, annotatable: false)
        }
        var summary = "Mindmap"
        if !diagram.title.isEmpty { summary += ", \(diagram.title)" }
        summary += ", \(nodes.count) node\(nodes.count == 1 ? "" : "s")"
        return LayeredGraphic.Graph(nodes: nodes, edges: edges, title: diagram.title, summary: summary)
    }
}
