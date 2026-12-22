import Foundation

// The diagrams the Apple clients lay out as graphics (ADR 0092), as their
// parsers read them, for the clients to draw.

/// The way a graph-shaped diagram flows, from its header or `direction`.
public enum DiagramDirection: Equatable, Sendable {
    case down, up, right, left

    /// Whether layers stack sideways.
    public var sideways: Bool { self == .right || self == .left }
}

/// A flowchart: its nodes, the edges between them and the subgraphs that
/// hold them, numbered as their parts are, with their text as the source
/// writes it, uncut, for a client that wraps text rather than cutting it.
/// Parsed by the same parser as the terminal's drawing, so it accepts the
/// same syntax and refuses it for the same reasons.
public struct FlowchartDiagram: Equatable, Sendable {
    public enum Shape: Equatable, Sendable {
        /// `[text]`, `(text)`, `([text])`, `((text))`, `[(text)]`, `{text}`.
        case box, round, stadium, circle, database, decision
    }

    public enum Stroke: Equatable, Sendable { case solid, dotted, thick }

    /// What an edge ends in at either endpoint.
    public enum Head: Equatable, Sendable { case arrow, cross, circle, none }

    public struct Node: Equatable, Sendable {
        /// The name the source uses for it.
        public let id: String
        /// The text drawn in it, a line for each `<br/>`.
        public let lines: [String]
        public let shape: Shape
        /// The innermost subgraph it is in, if any.
        public let subgraph: Int?
        /// The subgraph its id names, if any. Such a node stands for the
        /// subgraph in edges, which end on the subgraph's frame, and is not
        /// drawn itself, nor a part of its own.
        public let standsFor: Int?
    }

    /// A subgraph: a frame around the nodes and subgraphs it holds.
    public struct Subgraph: Equatable, Sendable {
        /// The name the source uses for it.
        public let id: String
        /// Its title, a line for each `<br/>`, or none.
        public let lines: [String]
        /// The subgraph it is in, which comes before it, if any.
        public let parent: Int?
        /// The way it flows, when it names one with `direction`.
        public let direction: DiagramDirection?
    }

    public struct Edge: Equatable, Sendable {
        /// Indexes of the nodes it leaves and enters, either of which may
        /// stand for a subgraph.
        public let from: Int
        public let to: Int
        public let stroke: Stroke
        public let head: Head
        public let tail: Head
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
    /// Subgraphs in the order the source declares them, each after the one
    /// it is in. A subgraph's index is its part's index.
    public let subgraphs: [Subgraph]

    init(_ chart: Flowchart.Chart, header: String, title: String) {
        self.header = header
        self.title = Self.lines(title).joined(separator: " ")
        direction = Self.direction(chart.flow)
        nodes = chart.nodes.indices.map { index in
            let node = chart.nodes[index]
            let shape: Shape = switch node.shape {
            case .box: .box
            case .round: .round
            case .stadium: .stadium
            case .circle: .circle
            case .database: .database
            case .decision: .decision
            }
            let group = chart.member.at(index) ?? -1, alias = chart.alias.at(index) ?? -1
            return Node(id: node.id, lines: Self.lines(chart.texts[index]), shape: shape,
                        subgraph: group < 0 ? nil : group, standsFor: alias < 0 ? nil : alias)
        }
        edges = chart.edges.indices.map { index in
            let edge = chart.edges[index]
            let stroke: Stroke = switch edge.stroke {
            case .solid: .solid
            case .dotted: .dotted
            case .thick: .thick
            }
            return Edge(from: edge.from, to: edge.to, stroke: stroke, head: Self.head(edge.head),
                        tail: Self.head(edge.tail), lines: Self.lines(chart.labels[index]))
        }
        subgraphs = chart.groups.map { group in
            Subgraph(id: group.id, lines: Self.lines(group.text), parent: group.parent < 0 ? nil : group.parent,
                     direction: group.flow.map(Self.direction))
        }
    }

    private static func head(_ marker: Layers.Head) -> Head {
        switch marker {
        case .arrow: .arrow
        case .cross: .cross
        case .circle: .circle
        case .none: .none
        }
    }

    static func direction(_ flow: Layers.Flow) -> DiagramDirection {
        switch flow {
        case .down: .down
        case .up: .up
        case .right: .right
        case .left: .left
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
    case sequence(SequenceDiagram)
    case classDiagram(ClassDiagram)
    case erDiagram(ERDiagram)
    case mindmap(MindmapDiagram)
    case pie(PieDiagram)
    case gantt(GanttDiagram)
    case timeline(TimelineDiagram)

    /// The diagram source holds, or why it isn't drawn: a type the clients
    /// don't draw, a source too large to read, or the reason its type's
    /// parser refuses it, as the terminal gives it.
    public static func read(_ source: String) -> Result<GraphDiagram, NotDrawn> {
        if source.size > Mermaid.maxSource {
            return .failure(NotDrawn("the source is larger than \(Mermaid.maxSource / 1024) KiB"))
        }
        if let state = StateDiagram.read(source) { return state.map { GraphDiagram.state($0) } }
        if let sequence = SequenceDiagram.read(source) { return sequence.map { GraphDiagram.sequence($0) } }
        let parts = Mermaid.read(source)
        let kind = Mermaid.firstWord(parts.header)
        do {
            switch true {
            case parts.failure != "": throw NotDrawn(parts.failure)
            case parts.header == "": throw NotDrawn("the diagram is empty")
            case kind == "flowchart" || kind == "graph":
                let chart = try Flowchart.parse(header: parts.header, lines: parts.body)
                return .success(.flowchart(FlowchartDiagram(chart, header: parts.header, title: parts.title)))
            case kind == "classDiagram": return .success(.classDiagram(try ClassDiagram.parse(parts)))
            case kind == "erDiagram": return .success(.erDiagram(try ERDiagram.parse(parts)))
            case kind == "mindmap": return .success(.mindmap(try MindmapDiagram.parse(parts)))
            case kind == "pie": return .success(.pie(try PieDiagram.parse(parts)))
            case kind == "gantt": return .success(.gantt(try GanttDiagram.parse(parts)))
            case kind == "timeline": return .success(.timeline(try TimelineDiagram.parse(parts)))
            default: throw NotDrawn("`\(kind)` diagrams aren't drawn yet")
            }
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
        case .sequence: .down
        case .classDiagram(let diagram): diagram.direction
        case .erDiagram(let diagram): diagram.direction
        case .mindmap, .pie, .gantt, .timeline: .down
        }
    }
}
