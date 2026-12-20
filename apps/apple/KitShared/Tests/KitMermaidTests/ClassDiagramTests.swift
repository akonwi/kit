import KitMermaid
import Testing

struct ClassDiagramTests {
    @Test(arguments: ["class-rejects-an-unclosed-class", "class-rejects-namespace", "class-rejects-unknown-direction"])
    func reportsTheTerminalRefusal(_ name: String) throws {
        let source = try FlowchartDiagramTests.fixture(name)
        let reason = try #require(try FlowchartDiagramTests.refusal(name))
        #expect(GraphDiagram.read(source) == .failure(reason))
    }

    @Test func sharedRelationshipAnnotationsKeepMultiplicity() throws {
        let source = try FlowchartDiagramTests.fixture("class-members-and-relationships")
        #expect(try DiagramAnnotationText.describe(source, Part(.edge, 0)) == [
            "Diagram: classDiagram", "Title: Sales", "Target: relationship Order *-- Line",
            "Label: contains", "From multiplicity: 1", "To multiplicity: 0..*",
        ])
    }

    @Test func membersAreGroupedAndRelationshipsKeepTheirEndpoints() throws {
        let source = """
        ---
        title: Sales
        ---
        classDiagram
            direction LR
            Order "1" *-- "0..*" Line: contains
            class Order["Purchase order"] {
                +total() Money
                -number: String
            }
            Line: +price Money
            Line..>Money
        """
        let diagram = try #require(ClassDiagram.read(source)).get()
        #expect(diagram.title == "Sales")
        #expect(diagram.direction == .right)
        #expect(diagram.classes.map(\.id) == ["Order", "Line", "Money"])
        let order = try #require(diagram.classes.first)
        #expect(order.label == "Purchase order")
        #expect(order.attributes == ["-number: String"])
        #expect(order.methods == ["+total() Money"])
        let contains = try #require(diagram.relations.first)
        #expect(contains.from == 0 && contains.to == 1)
        #expect(contains.connector == "*--")
        #expect(contains.fromCount == "1")
        #expect(contains.toCount == "0..*")
        #expect(contains.label == "contains")
        #expect(diagram.relations.last?.connector == "..>")
    }

    @Test func compactClassNamesDoNotBecomeAggregationMarkers() throws {
        let diagram = try #require(ClassDiagram.read("classDiagram\nA--order\nA --o Order")).get()
        #expect(diagram.classes.map(\.id) == ["A", "order", "Order"])
        #expect(diagram.relations.map(\.connector) == ["--", "--o"])
    }

    @Test func rejectsOversizedSourceBeforeParsing() throws {
        let source = "classDiagram\n" + String(repeating: "a", count: 16_384)
        let parsed = try #require(ClassDiagram.read(source))
        #expect(parsed == .failure(NotDrawn(reason: "the source is larger than 16 KiB")))
    }

}
