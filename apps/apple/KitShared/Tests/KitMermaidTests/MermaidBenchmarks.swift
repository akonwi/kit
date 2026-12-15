import CoreGraphics
import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

/// Times each stage of drawing a diagram, for comparing the cell path with
/// the graphical one and catching regressions by eye. It asserts nothing
/// about time, since timings depend on the machine and its load; run it with
/// `KIT_MERMAID_BENCH=1 swift test -c release --filter MermaidBenchmarks`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["KIT_MERMAID_BENCH"] == "1"))
struct MermaidBenchmarks {
    /// `testdata/mermaid` at the repository root.
    static let shared = (0..<6).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        .appendingPathComponent("testdata/mermaid")
    static let rounds = 20

    /// The median of rounds runs of body, in microseconds.
    static func median(_ body: () throws -> Void) rethrows -> Double {
        var samples: [Double] = []
        let clock = ContinuousClock()
        for _ in 0..<rounds {
            let elapsed = try clock.measure(body)
            samples.append(Double(elapsed.components.attoseconds) / 1e12 + Double(elapsed.components.seconds) * 1e6)
        }
        return samples.sorted()[samples.count / 2]
    }

    static func row(_ name: String, _ times: [(String, Double)], elements: Int) -> String {
        name.padding(toLength: 56, withPad: " ", startingAt: 0)
            + times.map { "\($0.0) \(String(format: "%8.1f", $0.1))µs" }.joined(separator: "  ")
            + "  \(elements) elements"
    }

    @Test func cellPath() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.shared.path)
            .filter { $0.hasSuffix(".mmd") }.sorted()
        let metrics = MermaidScene.Metrics(cell: CGSize(width: 7.2, height: 15), line: 1, scale: 2)
        var lines: [String] = []
        for name in names {
            let source = try String(contentsOf: Self.shared.appendingPathComponent(name), encoding: .utf8)
            guard case .success(let drawing) = Mermaid.render(source) else { continue }
            let render = Self.median { _ = Mermaid.render(source) }
            let scene = Self.median { _ = MermaidScene(drawing, metrics: metrics) }
            let elements = MermaidScene(drawing, metrics: metrics).elements.count
            lines.append(Self.row(name, [("parse+cells", render), ("scene", scene)], elements: elements))
        }
        print(lines.joined(separator: "\n"))
    }

    @Test func graphicPath() throws {
        let fonts = MermaidGraphic.Fonts.system(size: 13)
        var sources = try StateGraphicTests.names.map { ($0, try StateDiagramTests.fixture($0)) }
        sources.append(("at the limits", StateGraphicTests.atTheLimits))
        var lines: [String] = []
        for (name, source) in sources {
            let diagram = try StateDiagramTests.read(source)
            let read = Self.median { _ = StateDiagram.read(source) }
            let layout = try Self.median {
                _ = try StateGraphic.make(diagram, fonts: fonts, direction: diagram.direction,
                                          budget: LayoutBudget(.seconds(10)))
            }
            let graphic = try StateGraphic.make(diagram, fonts: fonts, direction: diagram.direction,
                                                budget: LayoutBudget(.seconds(10)))
            let points = (0..<1000).map { index in
                CGPoint(x: CGFloat((index * 7919) % 1000) / 1000 * graphic.size.width,
                        y: CGFloat((index * 104_729) % 1000) / 1000 * graphic.size.height)
            }
            let hits = Self.median { for point in points { _ = graphic.part(at: point) } }
            let withinBudget = (try? StateGraphic.make(diagram, fonts: fonts, direction: diagram.direction,
                                                      budget: LayoutBudget())) != nil
            lines.append(Self.row(name, [("read", read), ("layout", layout), ("1k hits", hits)],
                                  elements: graphic.elements.count)
                + (withinBudget ? "" : "  OVER BUDGET"))
        }
        print(lines.joined(separator: "\n"))
    }
}
