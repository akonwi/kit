@testable import KitMermaid
import Testing

struct ERDiagramTests {
    @Test(arguments: ["er-rejects-unclosed-entity", "er-rejects-malformed-attribute"])
    func reportsTheTerminalRefusal(_ name: String) throws {
        let source = try FlowchartDiagramTests.fixture(name)
        let reason = try #require(try FlowchartDiagramTests.refusal(name))
        #expect(GraphDiagram.read(source) == .failure(reason))
    }

    @Test func sharedFixtureMatchesParserAndAnnotationNumbering() throws {
        let source = try FlowchartDiagramTests.fixture("er-orders")
        let parsed = try GraphDiagram.read(source).get()
        guard case .erDiagram(let diagram) = parsed else { Issue.record("expected ER diagram"); return }
        #expect(diagram.title == "Orders")
        #expect(diagram.entities.map(\.id) == ["CUSTOMER", "ORDER", "SHIPMENT"])
        #expect(diagram.entities.map(\.attributes) == [
            ["int id PK", "string name"], ["int id PK", "int customerId FK"], [],
        ])
        #expect(diagram.relationships.map(\.fromEnd) == [.one, .many])
        #expect(diagram.relationships.map(\.toEnd) == [.optionalMany, .optionalOne])
        #expect(diagram.relationships.map(\.identifying) == [true, false])
        #expect(try DiagramAnnotationText.describe(source, Part(.node, 1)) == [
            "Diagram: erDiagram", "Title: Orders", "Target: entity ORDER",
            "Attributes: int id PK; int customerId FK",
        ])
        #expect(try DiagramAnnotationText.describe(source, Part(.edge, 0)) == [
            "Diagram: erDiagram", "Title: Orders", "Target: relationship CUSTOMER ||--o{ ORDER", "Label: places",
        ])
        #expect(try DiagramAnnotationText.describe(source, Part(.edge, 1)) == [
            "Diagram: erDiagram", "Title: Orders", "Target: relationship ORDER }|..o| SHIPMENT",
            "Label: travels in",
        ])
    }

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

    @Test func describesEntitiesAndReconstructsRelationshipTokens() throws {
        let source = """
        ---
        title: Orders
        ---
        erDiagram
            ORDER {
                int id PK
            }
            ORDER ||..o{ LINE : contains
            LINE }|--o| SHIPMENT : ships
        """
        #expect(try DiagramAnnotationText.describe(source, Part(.node, 0)) == [
            "Diagram: erDiagram", "Title: Orders", "Target: entity ORDER", "Attributes: int id PK",
        ])
        #expect(try DiagramAnnotationText.describe(source, Part(.edge, 0)) == [
            "Diagram: erDiagram", "Title: Orders", "Target: relationship ORDER ||..o{ LINE", "Label: contains",
        ])
        #expect(try DiagramAnnotationText.describe(source, Part(.edge, 1)) == [
            "Diagram: erDiagram", "Title: Orders", "Target: relationship LINE }|--o| SHIPMENT", "Label: ships",
        ])
    }

    @Test func refusesAnUnclosedEntity() {
        #expect(throws: NotDrawn(reason: "entity `ORDER` isn't closed")) {
            try ERDiagram.parse(Mermaid.read("erDiagram\nORDER {\nint id PK"))
        }
    }
}
