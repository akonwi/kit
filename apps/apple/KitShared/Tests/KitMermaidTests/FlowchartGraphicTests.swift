import CoreGraphics
import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

/// Flowcharts laid out as graphics (ADR 0092). Every layout passes
/// `GraphicChecks`; the tests here check what is particular to flowcharts:
/// shapes, strokes and endings.
struct FlowchartGraphicTests {
    static let fonts = MermaidGraphic.Fonts.system(size: 13)

    static func make(_ source: String, direction: DiagramDirection? = nil) throws -> (FlowchartDiagram, MermaidGraphic) {
        let diagram = try FlowchartDiagramTests.read(source)
        let graphic = try LayeredGraphic.make(FlowchartGraphic.graph(diagram), fonts: fonts,
                                              direction: LayeredGraphic.Direction(direction ?? diagram.direction),
                                              budget: LayoutBudget(.seconds(5)))
        return (diagram, graphic)
    }

    /// Every shape, with loops on each, and every stroke and ending.
    static let everyShape = """
    flowchart TD
      A[Box] --> B(Round) -.-> C([Stadium]) ==> D((Circle)) --x E[(Database)] --o F{Decision?}
      A --- F
      A --> A
      B -.-> B
      C ==>|again| C
      D --x D
      E --o E
      F -->|retry| F
      F ---|"and once more"| F
    """

    /// Every fixture drawn as a graphic, and every shape, passes the layout
    /// checks every graphic must, in every direction, standard and compact.
    /// One too wide for the terminal's columns is drawn too, within the
    /// graphic's own size limits.
    @Test(arguments: FlowchartDiagramTests.drawn + ["every-shape"])
    func everyLayoutIsReadable(_ name: String) throws {
        let source = name == "every-shape" ? Self.everyShape : try FlowchartDiagramTests.fixture(name)
        let diagram = try FlowchartDiagramTests.read(source)
        try GraphicChecks.expectEveryLayoutReadable(FlowchartGraphic.graph(diagram), fonts: Self.fonts, name)
    }

    /// Each node is drawn in the shape its brackets name, each a part to
    /// point at.
    @Test func drawsEachShape() throws {
        let (_, graphic) = try Self.make(FlowchartDiagramTests.fixture("flowchart-shapes-have-their-own-outlines"))
        let shapes = graphic.elements.compactMap { element -> MermaidGraphic.NodeShape? in
            if case .node(let shape, _) = element { return shape }
            return nil
        }
        #expect(shapes == [.box(radius: FlowchartGraphic.boxRadius), .box(radius: FlowchartGraphic.roundRadius), .stadium,
                           .circle, .cylinder(depth: LayeredGraphic.cylinderDepth), .diamond])
        #expect(graphic.parts == (0..<5).map { Part(.edge, $0) } + (0..<6).map { Part(.node, $0) })
        #expect(graphic.summary == "Flowchart, 6 nodes, 5 edges")
        for case .node(let shape, let rect) in graphic.elements {
            switch shape {
            case .circle: #expect(rect.width == rect.height)
            case .stadium, .diamond, .cylinder: #expect(rect.width > rect.height)
            default: break
            }
        }
    }

    /// Each edge keeps its stroke and its ending, loops included.
    @Test func drawsEachStrokeAndEnding() throws {
        let (_, graphic) = try Self.make(Self.everyShape)
        let edges = GraphicChecks.edges(graphic).sorted { $0.part.index < $1.part.index }
        #expect(edges.map(\.stroke) == [.solid, .dotted, .thick, .solid, .solid, .solid,
                                        .solid, .dotted, .thick, .solid, .solid, .solid, .solid])
        #expect(edges.map(\.ending) == [.arrow, .arrow, .arrow, .cross, .circle, .none,
                                        .arrow, .arrow, .arrow, .cross, .circle, .arrow, .none])
    }

    @Test(arguments: [DiagramDirection.right, .left, .down, .up])
    func bidirectionalEdgeHasTwoHeadsAndOnePart(_ direction: DiagramDirection) throws {
        let across = direction == .right || direction == .left
        let fixture = across ? "flowchart-bidirectional-droid-transcript" : "flowchart-bidirectional-vertical"
        let source = try FlowchartDiagramTests.fixture(fixture)
        let (diagram, graphic) = try Self.make(source, direction: direction)
        let index = across ? 1 : 0
        let part = Part(.edge, index)
        let edges = GraphicChecks.edges(graphic).sorted { $0.part.index < $1.part.index }
        let count = across ? 3 : 2
        #expect(diagram.edges.count == count)
        #expect(edges.map(\.part) == (0..<count).map { Part(.edge, $0) })
        #expect(edges.map(\.beginning) == (0..<count).map { $0 == index ? .arrow : .none })
        #expect(edges.map(\.ending) == Array(repeating: .arrow, count: count))
        let edge = try #require(edges.first { $0.part == part })
        let forward: CGVector = switch direction {
        case .right: CGVector(dx: 1, dy: 0)
        case .left: CGVector(dx: -1, dy: 0)
        case .down: CGVector(dx: 0, dy: 1)
        case .up: CGVector(dx: 0, dy: -1)
        }
        #expect(edge.head.direction == forward)
        #expect(edge.tail.direction == CGVector(dx: -forward.dx, dy: -forward.dy))
        #expect(try DiagramAnnotationText.summary(source, part) ==
                (across ? "edge Droid <--> Transcript" : "edge A <-->|sync| B"))
        // Both ends point at the same edge a little way in from the node borders.
        for end in [edge.tail, edge.head] {
            let point = CGPoint(x: end.tip.x - end.direction.dx * 8, y: end.tip.y - end.direction.dy * 8)
            #expect(graphic.part(at: point) == part)
        }
    }

    /// A loop leaves and enters its node on its outline, whatever its
    /// shape, and runs outside it.
    @Test(arguments: [DiagramDirection.down, .right])
    func loopsRunOutsideEveryShape(_ direction: DiagramDirection) throws {
        let (diagram, graphic) = try Self.make(Self.everyShape, direction: direction)
        let outlines = GraphicChecks.outlines(FlowchartGraphic.graph(diagram), graphic)
        for edge in GraphicChecks.edges(graphic) where diagram.edges[edge.part.index].from == diagram.edges[edge.part.index].to {
            let outline = outlines[diagram.edges[edge.part.index].from]
            #expect(outline.isOn(edge.start) && outline.isOn(edge.head.tip), "\(edge.part) on \(outline)")
            #expect(!edge.points(steps: 40).contains { outline.contains($0) }, "\(edge.part) inside \(outline)")
        }
    }

    /// Each subgraph is a frame under its title, around what it holds. A
    /// node named for a subgraph isn't drawn: edges naming it end on the
    /// subgraph's frame, and the subgraph is the part they point at.
    @Test(arguments: [DiagramDirection.down, .right])
    func subgraphsAreFramesEdgesMayEndOn(_ direction: DiagramDirection) throws {
        let (diagram, graphic) = try Self.make(FlowchartDiagramTests.fixture("flowchart-edges-may-name-subgraphs"),
                                               direction: direction)
        #expect(diagram.nodes.map(\.id) == ["A", "one", "B", "C", "D", "two"])
        #expect(Set(graphic.parts) == Set([0, 2, 3, 4].map { Part(.node, $0) } + (0..<3).map { Part(.edge, $0) }
            + (0..<2).map { Part(.subgraph, $0) }))
        #expect(graphic.summary == "Flowchart, 4 nodes, 3 edges, 2 subgraphs")
        #expect(GraphicChecks.words(graphic, .group) == ["one", "two"])
        #expect(GraphicChecks.words(graphic, .node) == ["A", "B", "C", "D"])

        let graph = FlowchartGraphic.graph(diagram)
        let frames = try GraphicChecks.frames(graph, graphic).map { try #require($0) }
        let boxes = GraphicChecks.nodeBoxes(graph, graphic)
        #expect(frames[0].contains(boxes[Part(.node, 2)]!) && frames[0].contains(boxes[Part(.node, 3)]!))
        #expect(frames[1].contains(boxes[Part(.node, 4)]!))
        /// Whether point is on rect's outline.
        func isOn(_ point: CGPoint, _ rect: CGRect) -> Bool {
            rect.insetBy(dx: -1.5, dy: -1.5).contains(point) && !rect.insetBy(dx: 1.5, dy: 1.5).contains(point)
        }
        let edges = GraphicChecks.edges(graphic)
        let into = try #require(edges.first { $0.part == Part(.edge, 0) })
        let between = try #require(edges.first { $0.part == Part(.edge, 2) })
        #expect(isOn(into.head.tip, frames[0]), "A --> one ends at \(into.head.tip), on \(frames[0])")
        #expect(isOn(between.start, frames[0]) && isOn(between.head.tip, frames[1]),
                "one --> two runs \(between.start) to \(between.head.tip), between \(frames)")
    }

    /// Nested subgraphs are framed one inside another, each under its own
    /// title, whole.
    @Test func nestedSubgraphsAreFramedInsideEachOther() throws {
        let (diagram, graphic) = try Self.make(
            FlowchartDiagramTests.fixture("flowchart-subgraphs-nest-and-flow-their-own-way"))
        let graph = FlowchartGraphic.graph(diagram)
        let frames = try GraphicChecks.frames(graph, graphic).map { try #require($0) }
        #expect(frames[0].contains(frames[1]))
        let boxes = GraphicChecks.nodeBoxes(graph, graphic)
        // Pages and State in Web; Keys in Edge cache; User, API and
        // Postgres outside both.
        for node in [2, 3] { #expect(frames[0].contains(boxes[Part(.node, node)]!) && !frames[1].contains(boxes[Part(.node, node)]!)) }
        #expect(frames[1].contains(boxes[Part(.node, 4)]!))
        for node in [0, 5, 6] { #expect(!frames[0].intersects(boxes[Part(.node, node)]!)) }
        #expect(GraphicChecks.words(graphic, .group) == ["Web", "app", "Edge", "cache"])
    }

    /// Flowing down or up, a frame's title sits one layer's gap from what
    /// the frame holds, and the drawing starts and ends where its frames
    /// do, with nothing kept beyond them.
    @Test(arguments: [DiagramDirection.down, .up])
    func titlesSitCloseToWhatTheirFramesHold(_ direction: DiagramDirection) throws {
        let (diagram, graphic) = try Self.make(FlowchartDiagramTests.fixture("flowchart-edges-may-name-subgraphs"),
                                               direction: direction)
        let graph = FlowchartGraphic.graph(diagram)
        let frames = try GraphicChecks.frames(graph, graphic).map { try #require($0) }
        let titles = GraphicChecks.titles(graph, graphic)
        let boxes = GraphicChecks.nodeBoxes(graph, graphic)
        // two holds D alone.
        let title = try #require(titles.first { $0.part == Part(.subgraph, 1) }).rect
        let d = try #require(boxes[Part(.node, 4)])
        #expect(abs(d.minY - title.maxY - LayeredLayout.layerGap) < 0.5, "\(direction): \(title), \(d)")
        let drawn = frames.reduce(boxes.values.reduce(CGRect.null) { $0.union($1) }) { $0.union($1) }
        #expect(abs(drawn.minY - LayeredGraphic.margin) < 0.5 && abs(graphic.size.height - drawn.maxY - LayeredGraphic.margin) < 1,
                "\(direction): \(drawn) in \(graphic.size)")
    }

    /// A subgraph pushed aside to make room for another carries what it
    /// holds with it: a chain inside it stays in a straight line.
    @Test(arguments: [DiagramDirection.down, .up, .right, .left])
    func aChainInAFramePushedAsideStaysStraight(_ direction: DiagramDirection) throws {
        let source = try FlowchartDiagramTests.fixture("flowchart-subgraphs-are-drawn-on-their-own-beneath-the-flowchart")
        for compact in direction.sideways ? [false] : [false, true] {
            let diagram = try FlowchartDiagramTests.read(source)
            let graph = FlowchartGraphic.graph(diagram)
            let graphic = try LayeredGraphic.make(graph, fonts: Self.fonts, direction: LayeredGraphic.Direction(direction),
                                                  compact: compact, budget: LayoutBudget(.seconds(5)))
            let boxes = GraphicChecks.nodeBoxes(graph, graphic)
            // UI --> Session client in Client; API --> SQLite in Server.
            for (a, b) in [(0, 1), (2, 3)] {
                let from = try #require(boxes[Part(.node, a)]), to = try #require(boxes[Part(.node, b)])
                let across = direction.sideways ? (from.midY, to.midY) : (from.midX, to.midX)
                #expect(abs(across.0 - across.1) < 0.5, "\(direction)\(compact ? " compact" : ""): \(from), \(to)")
            }
        }
    }

    /// An edge between a subgraph and what it holds isn't drawn as a
    /// graphic, though the terminal draws it in the subgraph's section.
    @Test func anEdgeIntoItsOwnSubgraphIsNotDrawn() throws {
        let source = "flowchart TD\n  subgraph one\n    B\n  end\n  one --> B\n"
        let diagram = try FlowchartDiagramTests.read(source)
        #expect(throws: NotDrawn(reason: "an edge joins a group to what it holds")) {
            try LayeredGraphic.make(FlowchartGraphic.graph(diagram), fonts: Self.fonts, direction: .down,
                                    budget: LayoutBudget(.seconds(5)))
        }
    }

    /// Text the terminal cuts is drawn whole, wrapped.
    @Test func wrapsTextRatherThanCuttingIt() throws {
        let (_, graphic) = try Self.make(FlowchartDiagramTests.fixture("flowchart-long-text-is-cut-short"))
        #expect(GraphicChecks.words(graphic, .node).filter { $0 == "long" }.count == 12)
        #expect(GraphicChecks.words(graphic, .label).filter { $0 == "label" }.count == 10)
    }

    /// Flowcharts are cached and fitted like any graphic: a sideways one
    /// too wide for a column flows down.
    @Test func fitsANarrowColumn() throws {
        let source = "flowchart LR\n  A[Start] --> B[Check the input] --> C{Valid?} -->|yes| D[Save it] --> E((Done))"
        let diagram = GraphDiagram.flowchart(try FlowchartDiagramTests.read(source))
        let cache = MermaidGraphicCache(limit: .seconds(30))
        let natural = try cache.graphic(diagram, source: source, fonts: Self.fonts).get()
        let down = try cache.graphic(diagram, source: source, fonts: Self.fonts, direction: .down).get()
        #expect(down.size.width < natural.size.width)
        #expect(try cache.graphic(diagram, source: source, fonts: Self.fonts, fitting: down.size.width).get() == down)
        #expect(cache.cached(source: source, fonts: Self.fonts, fitting: down.size.width)?.result == .success(down))
    }
}
