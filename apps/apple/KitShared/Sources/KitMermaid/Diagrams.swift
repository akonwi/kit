import Foundation

// The diagrams the Apple clients lay out as graphics (ADR 0092), as their
// parsers read them, for the clients to draw.

/// The way a graph-shaped diagram flows, from its header or `direction`.
public enum DiagramDirection: Equatable, Sendable {
    case down, up, right, left

    /// Whether layers stack sideways.
    public var sideways: Bool { self == .right || self == .left }
}

/// A flowchart without subgraphs: its nodes and the edges between them,
/// numbered as its parts are, with their text as the source writes it,
/// uncut, for a client that wraps text rather than cutting it. Parsed by
/// the same parser as the terminal's drawing, so it accepts the same syntax
/// and refuses it for the same reasons.
public struct FlowchartDiagram: Equatable, Sendable {
    public enum Shape: Equatable, Sendable {
        /// `[text]`, `(text)`, `([text])`, `((text))`, `[(text)]`, `{text}`.
        case box, round, stadium, circle, database, decision
    }

    public enum Stroke: Equatable, Sendable { case solid, dotted, thick }

    /// What an edge ends in at its target.
    public enum Head: Equatable, Sendable { case arrow, cross, circle, none }

    public struct Node: Equatable, Sendable {
        /// The name the source uses for it.
        public let id: String
        /// The text drawn in it, a line for each `<br/>`.
        public let lines: [String]
        public let shape: Shape
    }

    public struct Edge: Equatable, Sendable {
        /// Indexes of the nodes it leaves and enters.
        public let from: Int
        public let to: Int
        public let stroke: Stroke
        public let head: Head
        /// Its text, a line for each `<br/>`, or none.
        public let lines: [String]
    }

    /// The header naming the diagram, as the source writes it.
    public let header: String
    public let title: String
    public let direction: DiagramDirection
    /// Nodes in the order the source first names them. A node's index is
    /// its part's index.
    public let nodes: [Node]
    /// Edges in source order, each drawn once however often it's written.
    /// An edge's index is its part's index.
    public let edges: [Edge]

    init(_ chart: Flowchart.Chart, header: String, title: String) {
        self.header = header
        self.title = Self.lines(title).joined(separator: " ")
        direction = switch chart.flow {
        case .down: .down
        case .up: .up
        case .right: .right
        case .left: .left
        }
        nodes = chart.nodes.indices.map { index in
            let node = chart.nodes[index]
            let shape: Shape = switch node.shape {
            case .box, .elsewhere: .box
            case .round: .round
            case .stadium: .stadium
            case .circle: .circle
            case .database: .database
            case .decision: .decision
            }
            return Node(id: node.id, lines: Self.lines(chart.texts[index]), shape: shape)
        }
        edges = chart.edges.indices.map { index in
            let edge = chart.edges[index]
            let stroke: Stroke = switch edge.stroke {
            case .solid: .solid
            case .dotted: .dotted
            case .thick: .thick
            }
            let head: Head = switch edge.head {
            case .arrow: .arrow
            case .cross: .cross
            case .circle: .circle
            case .none: .none
            }
            return Edge(from: edge.from, to: edge.to, stroke: stroke, head: head, lines: Self.lines(chart.labels[index]))
        }
    }

    /// value's lines: broken at each `<br/>`, trimmed, without empty ones.
    static func lines(_ value: String) -> [String] {
        var broken = Go.replaceAll(value, "\t", " ")
        for brk in ["<br/>", "<br />", "<br>", "<BR>", "<BR/>", "<BR />"] {
            broken = Go.replaceAll(broken, brk, "\n")
        }
        return Go.split(broken, "\n").map(Go.trimSpace).filter { $0 != "" }
    }
}

/// A diagram the Apple clients lay out as a graphic (ADR 0092).
public enum GraphDiagram: Equatable, Sendable {
    case state(StateDiagram)
    case flowchart(FlowchartDiagram)

    /// The diagram source holds, why it can't be drawn, or nil when the
    /// clients draw it from Kit's cell layout: a sequence diagram, a
    /// flowchart with subgraphs, or a source no diagram type claims.
    public static func read(_ source: String) -> Result<GraphDiagram, NotDrawn>? {
        if let state = StateDiagram.read(source) { return state.map { GraphDiagram.state($0) } }
        // A source this large isn't read far enough to know its type; the
        // cell path explains it.
        if source.size > Mermaid.maxSource { return nil }
        let parts = Mermaid.read(source)
        let kind = Mermaid.firstWord(parts.header)
        guard parts.failure == "", kind == "flowchart" || kind == "graph" else { return nil }
        do {
            let chart = try Flowchart.parse(header: parts.header, lines: parts.body)
            // Subgraphs are drawn as sections of cells until the graphic
            // frames them.
            guard chart.groups.isEmpty else { return nil }
            return .success(.flowchart(FlowchartDiagram(chart, header: parts.header, title: parts.title)))
        } catch let notDrawn as NotDrawn {
            return .failure(notDrawn)
        } catch {
            return .failure(NotDrawn(String(describing: error)))
        }
    }

    /// The way the diagram flows, as its source asks.
    public var direction: DiagramDirection {
        switch self {
        case .state(let diagram): diagram.direction
        case .flowchart(let diagram): diagram.direction
        }
    }
}
