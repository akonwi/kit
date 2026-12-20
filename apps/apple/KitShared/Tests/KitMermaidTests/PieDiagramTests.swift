import CoreGraphics
import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

struct PieDiagramTests {
    static let names = ["pie-allocation", "pie-inline-title", "pie-rejects-negative", "pie-rejects-zero", "pie-rejects-duplicate"]

    @Test(arguments: names) func readsSharedFixtures(_ name: String) throws {
        let source = try FlowchartDiagramTests.fixture(name)
        switch GraphDiagram.read(source) {
        case .success(.pie(let diagram)):
            if name == "pie-allocation" {
                #expect(diagram.title == "Time allocation")
                #expect(diagram.showData)
                #expect(diagram.slices.map(\.label) == ["Build", "Review", "Support", "Unassigned"])
                #expect(diagram.slices.map(\.rawValue) == ["5.5", "3", "1.5", "0"])
                #expect(try DiagramAnnotationText.describe(source, Part(.node, 1)).contains("Target: slice Review"))
                #expect(try DiagramAnnotationText.describe(source, Part(.node, 1)).contains("Value: 3"))
            } else {
                #expect(name == "pie-inline-title")
                #expect(diagram.title == "Projects")
                #expect(!diagram.showData)
                #expect(diagram.slices.map(\.label) == ["Active", "Archived"])
            }
        case .failure(let refusal):
            #expect(name != "pie-allocation")
            #expect(try FlowchartDiagramTests.refusal(name) == refusal)
        default:
            Issue.record("\(name) did not read as a pie chart")
        }
    }

    @Test func enforcesHeaderTitleAndLimits() {
        #expect(GraphDiagram.read("pie  showData\n\"A\": 1") ==
                .failure(NotDrawn(reason: "unexpected text after `pie`")))
        #expect(GraphDiagram.read("pie\n\"A\": 1\ntitle Late") ==
                .failure(NotDrawn(reason: "pie title must appear once before slices")))
        #expect(GraphDiagram.read("pie\ntitle One\ntitle Two\n\"A\": 1") ==
                .failure(NotDrawn(reason: "pie title must appear once before slices")))
        #expect(GraphDiagram.read("pie showData title Projects\n\"A\": 1\ntitle Again") ==
                .failure(NotDrawn(reason: "pie title must appear once before slices")))
        #expect(GraphDiagram.read("pie  title Projects\n\"A\": 1") ==
                .failure(NotDrawn(reason: "unexpected text after `pie`")))
        guard case .success(.pie(let tied)) = GraphDiagram.read("pie title Exact tie\n\"A\": 29\n\"B\": 171") else {
            Issue.record("expected exact tie pie to parse")
            return
        }
        #expect(tied.percent(of: tied.slices[0]) == 15)
        let thirteen = (0..<13).map { "\"\($0)\": 1" }.joined(separator: "\n")
        #expect(GraphDiagram.read("pie\n\(thirteen)") == .failure(NotDrawn(reason: "more than 12 pie slices")))
    }

    @Test func inlineTitlesAndExactHalfPercentRounding() throws {
        let source = try FlowchartDiagramTests.fixture("pie-inline-title")
        guard case .pie(let inline) = try GraphDiagram.read(source).get(),
              case .pie(let tie) = try GraphDiagram.read("pie showData title Tie\n \"A\": 29\n \"B\": 171").get() else {
            Issue.record("expected pie charts")
            return
        }
        #expect(inline.title == "Projects")
        #expect(!inline.showData)
        #expect(tie.title == "Tie")
        #expect(tie.showData)
        #expect(tie.slices.map(tie.percent) == [15, 86])
    }

    @Test func wrapsLongLegendLabelsWithinTheChart() throws {
        let label = String(repeating: "First release candidate ", count: 7) + "final"
        let source = "pie\n\"\(label)\": 1"
        let diagram = try GraphDiagram.read(source).get()
        let fonts = MermaidGraphic.Fonts.system(size: 13)
        let graphic = try MermaidGraphic.make(diagram, fonts: fonts, direction: .down, compact: true,
                                              budget: LayoutBudget(.seconds(5)))
        let lines = graphic.elements.compactMap { element -> String? in
            guard case .text(let text, let point, .node) = element else { return nil }
            let half = GraphicText.width(text, fonts.node) / 2
            #expect(point.x - half >= 0 && point.x + half <= graphic.size.width)
            return text
        }
        #expect(lines.count > 1)
        #expect(lines.joined(separator: " ") == label + " — 100%")
    }

    @Test func drawsWedgesAndLegendAsTheSameTargets() throws {
        let source = try FlowchartDiagramTests.fixture("pie-allocation")
        guard case .pie(let diagram) = try GraphDiagram.read(source).get() else {
            Issue.record("expected a pie chart")
            return
        }
        let graphic = try PieGraphic.make(diagram, fonts: .system(size: 13), compact: false,
                                          budget: LayoutBudget(.seconds(5)))
        #expect(graphic.elements.count { if case .sector = $0 { true } else { false } } == 3)
        #expect(graphic.elements.count { if case .swatch = $0 { true } else { false } } == 4)
        for index in diagram.slices.indices {
            let count = graphic.hits.count { $0.part == Part(.node, index) }
            #expect(count == (diagram.slices[index].value == 0 ? 1 : 2))
        }
        for hit in graphic.hits {
            guard case .sector(let center, let radius, let start, let end) = hit.shape else { continue }
            for fraction in [0.2, 0.8] {
                let angle = start + (end - start) * fraction
                for reach in [0.15, 0.95] {
                    let point = CGPoint(x: center.x + sin(angle) * radius * reach,
                                        y: center.y - cos(angle) * radius * reach)
                    #expect(graphic.part(at: point) == hit.part)
                }
            }
        }
        let compact = try PieGraphic.make(diagram, fonts: .system(size: 13), compact: true,
                                          budget: LayoutBudget(.seconds(5)))
        #expect(compact.size.width < graphic.size.width)
        #expect(compact.size.height > graphic.size.height)
    }
}
