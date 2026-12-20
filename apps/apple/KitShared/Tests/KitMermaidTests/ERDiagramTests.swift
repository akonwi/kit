@testable import KitMermaid
import Testing

struct ERDiagramTests {
    @Test func readsAttributesAndKeepsCardinalityAtItsSourceEndpoint() throws {
        let diagram = try ERDiagram.parse(Mermaid.read("""
        ---
        title: Orders
        ---
        erDiagram
            direction LR
            ORDER {
                int id PK, FK "warehouse"
            }
            ORDER ||..o{ LINE : "contains items"
            LINE }|--o| SHIPMENT : ships
        """))
        #expect(diagram.title == "Orders")
        #expect(diagram.direction == .right)
        #expect(diagram.entities.map(\.id) == ["ORDER", "LINE", "SHIPMENT"])
        #expect(diagram.entities[0].attributes == ["int id PK, FK \"warehouse\""])
        #expect(diagram.relationships.map(\.fromEnd) == [.one, .many])
        #expect(diagram.relationships.map(\.toEnd) == [.optionalMany, .optionalOne])
        #expect(diagram.relationships.map(\.identifying) == [false, true])
        #expect(diagram.relationships.map(\.label) == ["contains items", "ships"])
    }

    @Test func refusesAnUnclosedEntity() {
        #expect(throws: NotDrawn(reason: "entity `ORDER` isn't closed")) {
            try ERDiagram.parse(Mermaid.read("erDiagram\nORDER {\nint id PK"))
        }
    }
}
