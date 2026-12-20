import CoreGraphics
import KitMermaid
@testable import KitMermaidScene
import Testing

struct ClassGraphicTests {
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
}
