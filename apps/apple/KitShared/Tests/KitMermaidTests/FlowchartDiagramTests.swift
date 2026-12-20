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

    /// Why the terminal doesn't draw a fixture, as its drawing records, or
    /// nil when it draws it.
    static func refusal(_ name: String) throws -> NotDrawn? {
        let drawn = try String(contentsOf: shared.appendingPathComponent("\(name).txt"), encoding: .utf8)
        guard drawn.hasPrefix("not drawn: ") else { return nil }
        return NotDrawn(reason: String(drawn.dropFirst("not drawn: ".count).dropLast()))
    }

    /// Every flowchart fixture, by name.
    static let names: [String] = {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: shared.path)) ?? []
        return files.filter { $0.hasPrefix("flowchart-") && $0.hasSuffix(".mmd") }.map { String($0.dropLast(4)) }.sorted()
    }()

    /// The flowchart fixtures drawn as graphics: every one the parser reads.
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
    /// reason, or with its nodes, edges and subgraphs numbered as
    /// annotations number them, each node in the shape they name and each
    /// in the subgraph they name. A node standing for a subgraph isn't a
    /// part.
    @Test(arguments: names) func readsAsTheTerminalNumbersIt(_ name: String) throws {
        let source = try Self.fixture(name)
        switch GraphDiagram.read(source) {
        case .failure(let notDrawn):
            #expect(try Self.refusal(name) == notDrawn, "\(name)")
        case .success(.state):
            Issue.record("\(name) read as a state diagram")
        case .success(.sequence):
            Issue.record("\(name) read as a sequence diagram")
        case .success(.classDiagram):
            Issue.record("\(name) read as a class diagram")
        case .success(.erDiagram):
            Issue.record("\(name) read as an entity relationship diagram")
        case .success(.mindmap):
            Issue.record("\(name) read as a mindmap")
        case .success(.pie):
            Issue.record("\(name) read as a pie chart")
        case .success(.gantt):
            Issue.record("\(name) read as a Gantt chart")
        case .success(.timeline):
            Issue.record("\(name) read as a timeline")
        case .success(.flowchart(let diagram)):
            /// The name an edge's end goes by in its summary.
            func end(_ node: Int) -> String {
                diagram.nodes[node].standsFor.map { "subgraph \(diagram.subgraphs[$0].id)" } ?? diagram.nodes[node].id
            }
            for (index, node) in diagram.nodes.enumerated() {
                if let subgraph = node.standsFor {
                    #expect(diagram.subgraphs[subgraph].id == node.id, "\(name): \(node.id)")
                    #expect(throws: NotDrawn.self) { try DiagramAnnotationText.summary(source, Part(.node, index)) }
                    continue
                }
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
                let text = try DiagramAnnotationText.describe(source, Part(.node, index)).joined(separator: "\n")
                let inside = node.subgraph.map { "In subgraph: \(diagram.subgraphs[$0].id)" }
                #expect(inside.map(text.contains) ?? !text.contains("In subgraph:"), "\(name): \(text)")
            }
            for (index, subgraph) in diagram.subgraphs.enumerated() {
                let summary = try DiagramAnnotationText.summary(source, Part(.subgraph, index))
                #expect(summary.hasPrefix("subgraph \(subgraph.id)"), "\(name): \(summary)")
                let text = try DiagramAnnotationText.describe(source, Part(.subgraph, index)).joined(separator: "\n")
                let inside = subgraph.parent.map { "In subgraph: \(diagram.subgraphs[$0].id)" }
                #expect(inside.map(text.contains) ?? !text.contains("In subgraph:"), "\(name): \(text)")
                if let parent = subgraph.parent { #expect(parent < index, "\(name)") }
            }
            for (index, edge) in diagram.edges.enumerated() {
                let summary = try DiagramAnnotationText.summary(source, Part(.edge, index))
                #expect(summary.hasPrefix("edge \(diagram.nodes[edge.from].id) ")
                    && summary.contains(" \(diagram.nodes[edge.to].id)"), "\(name): \(summary)")
                let text = try DiagramAnnotationText.describe(source, Part(.edge, index)).joined(separator: "\n")
                #expect(text.contains("From: \(end(edge.from))") && text.contains("To: \(end(edge.to))"),
                        "\(name): \(text)")
            }
            #expect(throws: NotDrawn.self) {
                try DiagramAnnotationText.summary(source, Part(.subgraph, diagram.subgraphs.count))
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

    /// Subgraphs nest, each after the one it is in, with their titles
    /// uncut and their own directions; nodes are in the innermost subgraph
    /// whose statements mention them, and a node named for a subgraph
    /// stands for it.
    @Test func readsSubgraphs() throws {
        let nested = try Self.read(Self.fixture("flowchart-subgraphs-nest-and-flow-their-own-way"))
        #expect(nested.subgraphs.map(\.id) == ["Web", "Cache"])
        #expect(nested.subgraphs.map(\.lines) == [["Web app"], ["Edge cache"]])
        #expect(nested.subgraphs.map(\.parent) == [nil, 0])
        #expect(nested.subgraphs.map(\.direction) == [.down, nil])
        #expect(nested.nodes.map(\.id) == ["U", "Web", "P", "S", "K", "API", "DB"])
        #expect(nested.nodes.map(\.subgraph) == [nil, nil, 0, 0, 1, nil, nil])
        #expect(nested.nodes.map(\.standsFor) == [nil, 0, nil, nil, nil, nil, nil])

        let taken = try Self.read(Self.fixture("flowchart-subgraphs-take-the-nodes-they-mention-when-they-end"))
        #expect(taken.nodes.map(\.id) == ["c1", "a2", "a1", "b1", "b2", "c2"])
        #expect(taken.nodes.map(\.subgraph) == [2, 0, 0, 1, 1, 2])

        let long = Array(repeating: "title", count: 10).joined(separator: " ")
        let titled = try Self.read("""
            flowchart TD
              subgraph one["\(long)"]
                A
              end
              subgraph "Two <br/> lines"
                B
              end
              subgraph three
                C
              end
            """)
        #expect(titled.subgraphs.map(\.lines) == [[long], ["Two", "lines"], ["three"]])
    }

    /// Each type the apps draw is read; others are refused, with why.
    @Test func readsEachTypeTheAppsDraw() throws {
        #expect(GraphDiagram.read("journey\n  title Pet care")
            == .failure(NotDrawn(reason: "`journey` diagrams aren't drawn yet")))
        #expect(GraphDiagram.read("") == .failure(NotDrawn(reason: "the diagram is empty")))
        #expect(GraphDiagram.read("---\ntitle: T\nflowchart TD")
            == .failure(NotDrawn(reason: "the frontmatter isn't closed")))
        #expect(GraphDiagram.read("flowchart TD\n" + String(repeating: "%% filler\n", count: 2000))
            == .failure(NotDrawn(reason: "the source is larger than 16 KiB")))
        guard case .success(.state(let state)) = GraphDiagram.read("stateDiagram-v2\n  [*] --> A") else {
            Issue.record("a state diagram isn't read")
            return
        }
        #expect(state.states.count == 2)
        guard case .success(.sequence(let sequence)) = GraphDiagram.read("sequenceDiagram\n  A->>B: hi") else {
            Issue.record("a sequence diagram isn't read")
            return
        }
        #expect(sequence.participants.map(\.id) == ["A", "B"])
        guard case .success(.erDiagram(let er)) = GraphDiagram.read("erDiagram\n  A ||--o{ B : has") else {
            Issue.record("an entity relationship diagram isn't read")
            return
        }
        #expect(er.entities.map(\.id) == ["A", "B"])
        #expect(GraphDiagram.read("sequenceDiagram LR\n  A->>B: hi")
            == .failure(NotDrawn(reason: "unexpected text after `sequenceDiagram`")))
        #expect(GraphDiagram.read("flowchart XY\n  A --> B") == .failure(NotDrawn(reason: "unknown direction `XY`")))
    }
}
