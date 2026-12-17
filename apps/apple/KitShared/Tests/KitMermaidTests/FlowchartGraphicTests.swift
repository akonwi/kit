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
        let cache = MermaidGraphicCache()
        let natural = try cache.graphic(diagram, source: source, fonts: Self.fonts).get()
        let down = try cache.graphic(diagram, source: source, fonts: Self.fonts, direction: .down).get()
        #expect(down.size.width < natural.size.width)
        #expect(try cache.graphic(diagram, source: source, fonts: Self.fonts, fitting: down.size.width).get() == down)
        #expect(cache.cached(source: source, fonts: Self.fonts, fitting: down.size.width)?.result == .success(down))
    }
}
