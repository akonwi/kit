import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

struct MindmapDiagramTests {
    static let names = ["mindmap-release", "mindmap-rejects-dedent", "mindmap-rejects-second-root",
                        "mindmap-rejects-directive"]

    @Test(arguments: names) func readsSharedFixtures(_ name: String) throws {
        let source = try FlowchartDiagramTests.fixture(name)
        switch GraphDiagram.read(source) {
        case .success(.mindmap(let diagram)):
            #expect(name == "mindmap-release")
            #expect(diagram.nodes.map(\.label) == ["Release", "Build", "Package", "Sign", "Verify", "Smoke test", "Publish"])
            #expect(diagram.nodes.map(\.parent) == [nil, 0, 1, 1, 0, 4, 0])
            #expect(diagram.nodes.map(\.shape) == [.circle, .box, .box, .box, .round, .box, .box])
            #expect(try DiagramAnnotationText.describe(source, Part(.node, 2)).contains("Parent: Build"))
            #expect(throws: NotDrawn.self) { try DiagramAnnotationText.describe(source, Part(.edge, 0)) }
        case .failure(let refusal):
            #expect(name != "mindmap-release")
            #expect(try FlowchartDiagramTests.refusal(name) == refusal)
        default:
            Issue.record("\(name) did not read as a mindmap")
        }
    }

    @Test func enforcesLimitsAndSyntax() {
        #expect(GraphDiagram.read("mindmap\n\troot") == .failure(NotDrawn(reason: "mindmap indentation uses spaces, not tabs")))
        #expect(GraphDiagram.read("mindmap\n") == .failure(NotDrawn(reason: "the mindmap has no nodes")))
        #expect(GraphDiagram.read("mindmap extra\n  Root") == .failure(NotDrawn(reason: "unexpected text after `mindmap`")))
        #expect(GraphDiagram.read("mindmap\nroot\n  bad id[Label]")
            == .failure(NotDrawn(reason: "unsupported mindmap node `bad id[Label]`")))
    }

    @Test func labelsCanContainDelimitersFromOtherShapes() throws {
        let source = "mindmap\n  root[Release (v2)]\n    check(Verify [signed])"
        guard case .mindmap(let diagram) = try GraphDiagram.read(source).get() else {
            Issue.record("expected a mindmap")
            return
        }
        #expect(diagram.nodes.map(\.label) == ["Release (v2)", "Verify [signed]"])
    }

    @Test func drawsOnlyNodesAsAnnotationTargets() throws {
        let source = try FlowchartDiagramTests.fixture("mindmap-release")
        guard case .success(.mindmap(let diagram)) = GraphDiagram.read(source) else {
            Issue.record("fixture refused")
            return
        }
        let graph = MindmapGraphic.graph(diagram)
        #expect(graph.edges.allSatisfy { $0.ending == .none && !$0.annotatable })
        let graphic = try LayeredGraphic.make(graph, fonts: .system(size: 13), direction: .down,
                                              budget: LayoutBudget(.seconds(5)))
        #expect(Set(graphic.parts) == Set(diagram.nodes.indices.map { Part(.node, $0) }))
    }
}
