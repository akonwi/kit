import CoreGraphics
@testable import KitMermaid
@testable import KitMermaidScene
import Testing

struct ERGraphicTests {
    @Test(arguments: ["er-orders", "er-sideways"])
    func sharedFixtureLayoutsAreReadable(_ name: String) throws {
        let source = try FlowchartDiagramTests.fixture(name)
        let parsed = try GraphDiagram.read(source).get()
        guard case .erDiagram(let diagram) = parsed else { Issue.record("expected ER diagram"); return }
        try GraphicChecks.expectEveryLayoutReadable(ERGraphic.graph(diagram), fonts: .system(size: 13), name)
    }

    @Test(arguments: [LayeredGraphic.Direction.down, .up, .left, .right])
    func entityTablesAndEndpointsUseTheLayeredLayout(_ direction: LayeredGraphic.Direction) throws {
        let diagram = try ERDiagram.parse(Mermaid.read("""
        erDiagram
          ORDER {
            int id PK
          }
          ORDER ||..o{ LINE : contains
        """))
        let graph = ERGraphic.graph(diagram)
        let drawing = try LayeredGraphic.make(graph, fonts: .system(size: 13), direction: direction,
                                              budget: LayoutBudget(.seconds(2)))
        let relationship = try #require(GraphicChecks.edges(drawing).first)
        #expect(relationship.beginning == .cardinality(.one))
        #expect(relationship.ending == .cardinality(.optionalMany))
        #expect(relationship.stroke == .dotted)
        #expect(drawing.elements.contains { if case .text("int id PK", _, .node) = $0 { true } else { false } })
        let start = MermaidGraphicPicture.cardinalityMarker(.one, relationship.tail)
        let finish = MermaidGraphicPicture.cardinalityMarker(.optionalMany, relationship.head)
        #expect(start.ring == nil)
        let ring = try #require(finish.ring)
        #expect(abs(hypot(ring.midX - relationship.head.tip.x, ring.midY - relationship.head.tip.y) - 11) < 0.01)
        GraphicChecks.expectReadable(graph, drawing, "ER attributes and cardinalities")
    }
}
