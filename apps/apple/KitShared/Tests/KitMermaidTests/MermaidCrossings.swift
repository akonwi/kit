#if os(macOS)
import CoreGraphics
import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

/// Counts where drawn edges cross, on every fixture the graphic draws and
/// every group test graph, in each direction, for comparing changes to
/// layout. It asserts nothing; it writes one line per drawing, tab
/// separated, to the file `KIT_MERMAID_CROSSINGS` names: name, direction,
/// crossings, edges. Run it with
/// `KIT_MERMAID_CROSSINGS=<file> swift test --filter MermaidCrossings`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["KIT_MERMAID_CROSSINGS"] != nil))
@MainActor struct MermaidCrossings {
    /// How many times the lines of two edges cross, other than where they
    /// meet at a node they share.
    static func crossings(_ a: [CGPoint], _ b: [CGPoint]) -> Int {
        func turn(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> CGFloat {
            (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
        }
        var found = 0
        for (p, q) in zip(a, a.dropFirst()) {
            for (r, s) in zip(b, b.dropFirst())
            where turn(p, q, r) * turn(p, q, s) < 0 && turn(r, s, p) * turn(r, s, q) < 0 {
                found += 1
            }
        }
        return found
    }

    @Test func countsCrossings() throws {
        let file = try #require(ProcessInfo.processInfo.environment["KIT_MERMAID_CROSSINGS"])
        let fonts = MermaidGraphic.Fonts.system(size: 13)
        var graphs: [(String, LayeredGraphic.Graph)] = []
        for (name, source) in try MermaidSnapshots.sources() {
            let diagram = try #require(try GraphDiagram.read(source)?.get())
            if let graph = LayeredGraphic.graph(diagram) { graphs.append((name, graph)) }
        }
        graphs += [("group-crossing", GroupGraphicTests.crossing), ("group-own-direction", GroupGraphicTests.ownDirection),
                   ("group-loops", GroupGraphicTests.loops), ("group-mixed", GroupGraphicTests.mixed)]
        var lines: [String] = []
        var total = 0
        for (name, graph) in graphs {
            for direction in [LayeredGraphic.Direction.down, .up, .right, .left] {
                let line: String
                do {
                    let graphic = try LayeredGraphic.make(graph, fonts: fonts, direction: direction,
                                                          budget: LayoutBudget(.seconds(10)))
                    let edges = GraphicChecks.edges(graphic).map { $0.points(steps: 20) }
                    var count = 0
                    for (i, a) in edges.enumerated() {
                        for b in edges[(i + 1)...] { count += Self.crossings(a, b) }
                    }
                    total += count
                    line = "\(name)\t\(direction)\t\(count)\t\(edges.count)"
                } catch {
                    line = "\(name)\t\(direction)\tnot drawn\t\(error)"
                }
                lines.append(line)
            }
        }
        lines.append("total\t\t\(total)\t")
        try (lines.joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    }
}
#endif
