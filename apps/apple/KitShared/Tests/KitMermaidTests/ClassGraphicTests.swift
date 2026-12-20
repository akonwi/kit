import CoreGraphics
import KitMermaid
@testable import KitMermaidScene
import Testing

struct ClassGraphicTests {
    static let drawn = ["class-inheritance", "class-members-and-relationships"]

    @Test(arguments: drawn)
    func sharedLayoutsAreReadable(_ name: String) throws {
        let source = try FlowchartDiagramTests.fixture(name)
        let parsed = try GraphDiagram.read(source).get()
        guard case .classDiagram(let diagram) = parsed else { Issue.record("expected class diagram"); return }
        try GraphicChecks.expectEveryLayoutReadable(ClassGraphic.graph(diagram), fonts: .system(size: 13), name,
                                                     directions: [.down, .up, .right, .left])
    }

    @Test(arguments: [LayeredGraphic.Direction.down, .up, .right, .left])
    func compartmentsStayUpright(_ direction: LayeredGraphic.Direction) throws {
        let graph = LayeredGraphic.Graph(nodes: [
            LayeredGraphic.Node(shape: .box(radius: 3), lines: ["Order"], part: Part(.node, 0), group: nil,
                                sections: [["-number"], ["+total()"]]),
        ], edges: [], title: "", summary: "Class diagram")
        let drawing = try LayeredGraphic.make(graph, fonts: .system(size: 13), direction: direction,
                                              budget: LayoutBudget(.seconds(5)))
        let rows = drawing.elements.compactMap { element -> (String, CGPoint)? in
            if case .text(let text, let center, _) = element { return (text, center) }
            return nil
        }
        let dividers = drawing.elements.compactMap { element -> CGFloat? in
            if case .rule(let from, _) = element { return from.y }
            return nil
        }
        try #require(rows.map(\.0) == ["Order", "-number", "+total()"])
        try #require(dividers.count == 2)
        #expect(rows[0].1.y < dividers[0] && dividers[0] < rows[1].1.y)
        #expect(rows[1].1.y < dividers[1] && dividers[1] < rows[2].1.y)
    }

    @Test(arguments: [LayeredGraphic.Direction.down, .up, .right, .left])
    func relationshipsKeepMarkersOnTheirSourceEnds(_ direction: LayeredGraphic.Direction) throws {
        let diagram = try #require(ClassDiagram.read("""
        classDiagram
            Parent <|.. Child
            Child *--o Part
        """)).get()
        let graph = ClassGraphic.graph(diagram)
        let drawing = try LayeredGraphic.make(graph, fonts: .system(size: 13), direction: direction,
                                              budget: LayoutBudget(.seconds(5)))
        let edges = GraphicChecks.edges(drawing).sorted { $0.part.index < $1.part.index }
        try #require(edges.count == 2)
        #expect(edges[0].stroke == .dotted && edges[0].beginning == .triangle && edges[0].ending == .none)
        #expect(edges[1].stroke == .solid && edges[1].beginning == .filledDiamond && edges[1].ending == .hollowDiamond)
        for edge in edges {
            let source = try #require(drawing.hits.first {
                $0.part == Part(.node, diagram.relations[edge.part.index].from)
            })
            guard case .box(let box) = source.shape else { Issue.record("class box missing"); continue }
            let side = switch direction {
            case .down: abs(edge.start.y - box.maxY)
            case .up: abs(edge.start.y - box.minY)
            case .right: abs(edge.start.x - box.maxX)
            case .left: abs(edge.start.x - box.minX)
            }
            #expect(side < 0.01)
        }
    }


    @Test(arguments: [LayeredGraphic.Direction.down, .up, .right, .left])
    func multiplicitiesStayNextToTheirOwnClass(_ direction: LayeredGraphic.Direction) throws {
        let diagram = try #require(ClassDiagram.read("classDiagram\nOrder \"1\" *-- \"0..*\" Line: contains")).get()
        for compact in [false, true] {
            let drawing = try LayeredGraphic.make(ClassGraphic.graph(diagram), fonts: .system(size: 13),
                                                  direction: direction, compact: compact,
                                                  budget: LayoutBudget(.seconds(5)))
            let edge = try #require(GraphicChecks.edges(drawing).first)
            let captions = drawing.elements.compactMap { element -> (String, CGPoint)? in
                if case .text(let text, let point, .label) = element { return (text, point) }
                return nil
            }
            for (text, tip, other) in [("1", edge.start, edge.head.tip), ("0..*", edge.head.tip, edge.start)] {
                let point = try #require(captions.first { $0.0 == text }?.1)
                func distance(_ end: CGPoint) -> CGFloat { hypot(point.x - end.x, point.y - end.y) }
                #expect(distance(tip) < distance(other))
                #expect(drawing.part(at: point) == Part(.edge, 0))
            }
        }
    }

}
