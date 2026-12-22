import CoreGraphics
import Foundation
import KitMermaid

/// A flowchart laid out as a graphic (ADR 0092), drawn by `LayeredGraphic`:
/// each node in the shape its brackets name, each edge in its stroke, with
/// its own endpoint markers, and each subgraph as a frame around what it holds.
enum FlowchartGraphic {
    /// The radius of a box's corners, and of a rounded node's.
    static let boxRadius: CGFloat = 3
    static let roundRadius: CGFloat = 12

    /// The flowchart as a graph: its nodes, edges and subgraphs in order, so
    /// each part's index is the parser's. A node standing for a subgraph
    /// isn't drawn; edges naming it end on the subgraph's frame.
    static func graph(_ diagram: FlowchartDiagram) -> LayeredGraphic.Graph {
        // Where each of the diagram's nodes is in the graph: a node drawn,
        // or a group past the nodes.
        var drawn: [Int] = []
        for (index, node) in diagram.nodes.enumerated() where node.standsFor == nil { drawn.append(index) }
        var vertex = [Int](repeating: 0, count: diagram.nodes.count)
        for (at, index) in drawn.enumerated() { vertex[index] = at }
        for (index, node) in diagram.nodes.enumerated() {
            if let group = node.standsFor { vertex[index] = drawn.count + group }
        }
        let nodes = drawn.map { index in
            let node = diagram.nodes[index]
            let shape: MermaidGraphic.NodeShape = switch node.shape {
            case .box: .box(radius: boxRadius)
            case .round: .box(radius: roundRadius)
            case .stadium: .stadium
            case .circle: .circle
            case .database: .cylinder(depth: LayeredGraphic.cylinderDepth)
            case .decision: .diamond
            }
            return LayeredGraphic.Node(shape: shape, lines: node.lines, part: Part(.node, index), group: node.subgraph)
        }
        let edges = diagram.edges.enumerated().map { index, edge in
            let stroke: MermaidGraphic.Stroke = switch edge.stroke {
            case .solid: .solid
            case .dotted: .dotted
            case .thick: .thick
            }
            return LayeredGraphic.Edge(from: vertex[edge.from], to: vertex[edge.to], lines: edge.lines,
                                       part: Part(.edge, index), stroke: stroke, ending: marker(edge.head),
                                       beginning: marker(edge.tail))
        }
        let groups = diagram.subgraphs.enumerated().map { index, subgraph in
            LayeredGraphic.Group(lines: subgraph.lines, part: Part(.subgraph, index), parent: subgraph.parent,
                                 direction: subgraph.direction.map { LayeredGraphic.Direction($0) })
        }
        var summary = "Flowchart"
        if !diagram.title.isEmpty { summary += ", \(diagram.title)" }
        summary += ", \(counted(nodes.count, "node")), \(counted(edges.count, "edge"))"
        if !groups.isEmpty { summary += ", \(counted(groups.count, "subgraph"))" }
        return LayeredGraphic.Graph(nodes: nodes, edges: edges, groups: groups, title: diagram.title, summary: summary)
    }

    private static func marker(_ head: FlowchartDiagram.Head) -> MermaidGraphic.Ending {
        switch head {
        case .arrow: .arrow
        case .cross: .cross
        case .circle: .circle
        case .none: .none
        }
    }

    /// A count of things, named singly or plurally.
    private static func counted(_ count: Int, _ thing: String) -> String {
        "\(count) \(thing)\(count == 1 ? "" : "s")"
    }
}

extension LayeredGraphic {
    /// A diagram as the graph it's drawn from, or nil for one that isn't
    /// a graph: a sequence diagram.
    static func graph(_ diagram: GraphDiagram) -> Graph? {
        switch diagram {
        case .state(let state): StateGraphic.graph(state)
        case .flowchart(let flowchart): FlowchartGraphic.graph(flowchart)
        case .sequence: nil
        case .classDiagram(let diagram): ClassGraphic.graph(diagram)
        case .erDiagram(let diagram): ERGraphic.graph(diagram)
        case .mindmap(let diagram): MindmapGraphic.graph(diagram)
        case .pie, .gantt, .timeline: nil
        }
    }
}

extension MermaidGraphic {
    /// A diagram laid out as a graphic: a graph with the layered layout,
    /// flowing direction, and a sequence diagram in its columns, whatever
    /// the direction. compact is for a narrow column: text the same size,
    /// wrapped sooner, and closer spacing.
    static func make(_ diagram: GraphDiagram, fonts: Fonts, direction: LayeredGraphic.Direction, compact: Bool = false,
                     groupFit: LayeredGraphic.GroupFit = .source, budget: LayoutBudget) throws -> MermaidGraphic {
        if case .sequence(let sequence) = diagram {
            return try SequenceGraphic.make(sequence, fonts: fonts, compact: compact, budget: budget)
        }
        if case .pie(let pie) = diagram {
            return try PieGraphic.make(pie, fonts: fonts, compact: compact, budget: budget)
        }
        if case .gantt(let gantt) = diagram {
            return try GanttGraphic.make(gantt, fonts: fonts, compact: compact, budget: budget)
        }
        if case .timeline(let timeline) = diagram {
            return try TimelineGraphic.make(timeline, fonts: fonts, compact: compact, budget: budget)
        }
        guard let graph = LayeredGraphic.graph(diagram) else { throw NotDrawn(reason: "the diagram isn't a graph") }
        return try LayeredGraphic.make(graph, fonts: fonts, direction: direction, compact: compact,
                                       groupFit: groupFit, budget: budget)
    }
}
