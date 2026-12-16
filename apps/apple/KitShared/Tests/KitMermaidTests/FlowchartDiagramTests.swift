import Foundation
import KitMermaid
import Testing

/// Flowcharts as the Apple clients read them to lay out as graphics
/// (ADR 0092): the terminal's parser, its numbering and its reasons, with
/// the text uncut.
struct FlowchartDiagramTests {
    /// `testdata/mermaid` at the repository root, the terminal's fixtures.
    static let shared = (0..<6).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        .appendingPathComponent("testdata/mermaid")

    static func fixture(_ name: String) throws -> String {
        try String(contentsOf: shared.appendingPathComponent("\(name).mmd"), encoding: .utf8)
    }

    /// Every flowchart fixture, by name.
    static let names: [String] = {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: shared.path)) ?? []
        return files.filter { $0.hasPrefix("flowchart-") && $0.hasSuffix(".mmd") }.map { String($0.dropLast(4)) }.sorted()
    }()

    /// The flowchart fixtures drawn as graphics: those without subgraphs.
    static let drawn: [String] = names.filter { name in
        guard let source = try? fixture(name), case .success(.flowchart) = GraphDiagram.read(source) else { return false }
        return true
    }

    static func read(_ source: String) throws -> FlowchartDiagram {
        guard case .success(.flowchart(let diagram)) = GraphDiagram.read(source) else {
            throw NotDrawn(reason: "not a flowchart drawn as a graphic: \(String(describing: GraphDiagram.read(source)))")
        }
        return diagram
    }

    @Test func fixturesArePresent() {
        #expect(Self.names.count > 60)
        #expect(Self.drawn.count > 30)
    }

    /// Each fixture reads as the terminal's parser reads it: refused for its
    /// reason, drawn from cells when it has subgraphs, and otherwise with
    /// its nodes and edges numbered as annotations number them, each node
    /// in the shape they name.
    @Test(arguments: names) func readsAsTheTerminalNumbersIt(_ name: String) throws {
        let source = try Self.fixture(name)
        switch GraphDiagram.read(source) {
        case nil:
            #expect(source.contains("subgraph"), "\(name) isn't read")
        case .failure(let notDrawn):
            #expect(Mermaid.render(source) == .failure(notDrawn), "\(name)")
        case .success(.state):
            Issue.record("\(name) read as a state diagram")
        case .success(.flowchart(let diagram)):
            for (index, node) in diagram.nodes.enumerated() {
                let summary = try DiagramAnnotationText.summary(source, Part(.node, index))
                let shape = switch node.shape {
                case .box: "box"
                case .round: "rounded"
                case .stadium: "stadium"
                case .circle: "circle"
                case .database: "database"
                case .decision: "decision"
                }
                #expect(summary.hasPrefix("node \(node.id)") && summary.hasSuffix("(\(shape))"), "\(name): \(summary)")
            }
            for (index, edge) in diagram.edges.enumerated() {
                let summary = try DiagramAnnotationText.summary(source, Part(.edge, index))
                #expect(summary.hasPrefix("edge \(diagram.nodes[edge.from].id) ")
                    && summary.contains(" \(diagram.nodes[edge.to].id)"), "\(name): \(summary)")
            }
            #expect(throws: NotDrawn.self) { try DiagramAnnotationText.summary(source, Part(.edge, diagram.edges.count)) }
            #expect(throws: NotDrawn.self) { try DiagramAnnotationText.summary(source, Part(.node, diagram.nodes.count)) }
        }
    }

    /// Text the terminal cuts short is kept whole, to wrap.
    @Test func keepsTheTextTheTerminalCuts() throws {
        let diagram = try Self.read(Self.fixture("flowchart-long-text-is-cut-short"))
        let long = Array(repeating: "long", count: 12).joined(separator: " ")
        let label = Array(repeating: "label", count: 10).joined(separator: " ")
        #expect(diagram.nodes.map(\.lines) == [[long], ["B"]])
        #expect(diagram.edges.map(\.lines) == [[label]])
        #expect(diagram.direction == .right)
    }

    @Test func readsShapesStrokesAndHeads() throws {
        let shapes = try Self.read(Self.fixture("flowchart-shapes-have-their-own-outlines"))
        #expect(shapes.nodes.map(\.shape) == [.box, .round, .stadium, .circle, .database, .decision])
        #expect(shapes.nodes.map(\.lines) == [["Box"], ["Round"], ["Stadium"], ["Circle"], ["Database"], ["Decision?"]])
        let links = try Self.read(Self.fixture("flowchart-dotted-and-thick-links"))
        #expect(links.edges.map(\.stroke) == [.dotted, .thick, .solid, .dotted, .thick])
        #expect(links.edges.map(\.head) == [.arrow, .arrow, .none, .none, .none])
        let ends = try Self.read(Self.fixture("flowchart-crosses-and-circles-end-links"))
        #expect(ends.edges.map(\.head) == [.cross, .circle])
    }

    /// `<br/>` breaks a node's or a link's text into lines; quotes are
    /// dropped, and a repeated edge is read once, with its first text.
    @Test func breaksTextIntoLines() throws {
        let source = """
        ---
        title: Two <br/> lines
        ---
        graph LR
          A["one<br/>two"] -->|"x <br> y"| B((three<BR />four))
          A -->|"x <br> y"| B
        """
        let diagram = try Self.read(source)
        #expect(diagram.title == "Two lines")
        #expect(diagram.header == "graph LR")
        #expect(diagram.nodes.map(\.lines) == [["one", "two"], ["three", "four"]])
        #expect(diagram.edges.map(\.lines) == [["x", "y"]])
    }

    @Test func readsOnlyWhatIsDrawnAsAGraphic() throws {
        #expect(GraphDiagram.read(try Self.fixture("flowchart-docs-subgraph-example")) == nil)
        #expect(GraphDiagram.read("sequenceDiagram\n  A->>B: hi") == nil)
        #expect(GraphDiagram.read("classDiagram\n  A <|-- B") == nil)
        #expect(GraphDiagram.read("") == nil)
        guard case .success(.state(let state)) = GraphDiagram.read("stateDiagram-v2\n  [*] --> A") else {
            Issue.record("a state diagram isn't read")
            return
        }
        #expect(state.states.count == 2)
        #expect(GraphDiagram.read("flowchart XY\n  A --> B") == .failure(NotDrawn(reason: "unknown direction `XY`")))
    }
}
