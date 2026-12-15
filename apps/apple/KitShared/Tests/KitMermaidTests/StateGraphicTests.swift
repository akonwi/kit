import CoreGraphics
import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

/// State diagrams laid out as graphics (ADR 0092), checked as a reader would
/// check them: every part can be pointed at, nothing is drawn over a state
/// or another label, every transition runs between its states, and no text
/// is cut.
struct StateGraphicTests {
    static let fonts = MermaidGraphic.Fonts.system(size: 13)
    static let names = ["state-branch-merge-and-long-label", "state-descriptions-and-loops", "state-issue-281-flat"]

    static func make(_ source: String, direction: StateDiagram.Direction? = nil,
                     budget: LayoutBudget = LayoutBudget(.seconds(5))) throws -> (StateDiagram, MermaidGraphic) {
        let diagram = try StateDiagramTests.read(source)
        let graphic = try StateGraphic.make(diagram, fonts: fonts, direction: direction ?? diagram.direction, budget: budget)
        return (diagram, graphic)
    }

    static func boxes(_ graphic: MermaidGraphic) -> [Part: CGRect] {
        var result: [Part: CGRect] = [:]
        for hit in graphic.hits {
            if case .box(let rect) = hit.shape, hit.part.target == .state { result[hit.part] = rect }
        }
        return result
    }

    static func plates(_ graphic: MermaidGraphic) -> [CGRect] {
        graphic.elements.compactMap { element -> CGRect? in
            if case .plate(let rect) = element { return rect }
            return nil
        }
    }

    static func edges(_ graphic: MermaidGraphic) -> [MermaidGraphic.Edge] {
        graphic.elements.compactMap { element -> MermaidGraphic.Edge? in
            if case .edge(let edge) = element { return edge }
            return nil
        }
    }

    @Test(arguments: names)
    func everyPartCanBePointedAt(_ name: String) throws {
        let (diagram, graphic) = try Self.make(StateDiagramTests.fixture(name))
        let boxes = Self.boxes(graphic)
        for index in diagram.states.indices {
            let box = try #require(boxes[Part(.state, index)], "state \(index)")
            #expect(graphic.part(at: CGPoint(x: box.midX, y: box.midY)) == Part(.state, index), "state \(index)")
        }
        for (index, transition) in diagram.transitions.enumerated() {
            let part = Part(.transition, index)
            let edge = try #require(Self.edges(graphic).first { $0.part == part }, "transition \(index)")
            let reached = edge.points().contains { graphic.part(at: $0) == part }
                || graphic.hits.contains { hit in
                    guard hit.part == part, case .box(let rect) = hit.shape else { return false }
                    return graphic.part(at: CGPoint(x: rect.midX, y: rect.midY)) == part
                }
            #expect(reached, "transition \(index) \(transition.text)")
        }
        #expect(Set(graphic.parts) == Set(diagram.states.indices.map { Part(.state, $0) }
            + diagram.transitions.indices.map { Part(.transition, $0) }))
        #expect(graphic.part(at: CGPoint(x: -20, y: -20)) == nil)
    }

    @Test(arguments: names)
    func nothingIsDrawnOverAStateOrALabel(_ name: String) throws {
        let (_, graphic) = try Self.make(StateDiagramTests.fixture(name))
        let boxes = Array(Self.boxes(graphic).values)
        let plates = Self.plates(graphic)
        for (i, a) in boxes.enumerated() {
            for b in boxes[(i + 1)...] { #expect(!a.insetBy(dx: -4, dy: -4).intersects(b), "\(a) and \(b)") }
            for plate in plates { #expect(!a.intersects(plate), "\(a) under \(plate)") }
        }
        for (i, a) in plates.enumerated() {
            for b in plates[(i + 1)...] { #expect(!a.intersects(b), "\(a) and \(b)") }
        }
        let bounds = CGRect(origin: .zero, size: graphic.size)
        for rect in boxes + plates { #expect(bounds.contains(rect), "\(rect) outside \(graphic.size)") }
    }

    @Test(arguments: names)
    func transitionsRunBetweenTheirStates(_ name: String) throws {
        let (diagram, graphic) = try Self.make(StateDiagramTests.fixture(name))
        let boxes = Self.boxes(graphic)
        for edge in Self.edges(graphic) {
            let transition = diagram.transitions[edge.part.index]
            let from = try #require(boxes[Part(.state, transition.from)]).insetBy(dx: -2, dy: -2)
            let to = try #require(boxes[Part(.state, transition.to)]).insetBy(dx: -2, dy: -2)
            #expect(from.contains(edge.start), "\(transition) starts at \(edge.start), not on \(from)")
            #expect(to.contains(edge.head.tip), "\(transition) ends at \(edge.head.tip), not on \(to)")
        }
    }

    @Test(arguments: names)
    func textIsWrappedNeverCut(_ name: String) throws {
        let (diagram, graphic) = try Self.make(StateDiagramTests.fixture(name))
        var drawn: [String] = []
        for case .text(let text, at: _, let role) in graphic.elements where role == .label {
            drawn += text.split(separator: " ").map(String.init)
        }
        let written = diagram.transitions.flatMap { $0.lines.flatMap { $0.split(separator: " ").map(String.init) } }
        #expect(drawn.sorted() == written.sorted())
        #expect(!drawn.contains { $0.contains("…") })
    }

    /// A merge draws one arrowhead for each transition into the state.
    @Test func aMergeKeepsAnArrowheadPerTransition() throws {
        let (_, graphic) = try Self.make(StateDiagramTests.fixture("state-branch-merge-and-long-label"))
        // Done (6) is entered from Running and from Rejected.
        let tips = Self.edges(graphic).filter { [5, 8].contains($0.part.index) }.map(\.head.tip)
        #expect(tips.count == 2)
        #expect(abs(tips[0].x - tips[1].x) >= 8)
    }

    @Test func aLoopOnAStateSitsBesideIt() throws {
        let (_, graphic) = try Self.make(StateDiagramTests.fixture("state-descriptions-and-loops"))
        let waiting = try #require(Self.boxes(graphic)[Part(.state, 0)])
        let loop = try #require(Self.edges(graphic).first { $0.part == Part(.transition, 1) })
        #expect(loop.points().allSatisfy { $0.x >= waiting.maxX - 0.5 })
        #expect(abs(loop.start.x - waiting.maxX) < 0.01 && abs(loop.head.tip.x - waiting.maxX) < 0.01)
    }

    @Test func flowsTheWayTheSourceSays() throws {
        let source = "stateDiagram-v2\n  direction LR\n  [*] --> A\n  A --> B\n  B --> [*]"
        let (_, sideways) = try Self.make(source)
        let boxes = Self.boxes(sideways)
        let a = try #require(boxes[Part(.state, 1)]), b = try #require(boxes[Part(.state, 2)])
        #expect(b.minX > a.maxX)
        #expect(abs(a.midY - b.midY) < 0.5)
        let (_, up) = try Self.make(source, direction: .up)
        let upA = try #require(Self.boxes(up)[Part(.state, 1)]), upB = try #require(Self.boxes(up)[Part(.state, 2)])
        #expect(upB.maxY < upA.minY)
    }

    /// On a narrow column, a diagram flowing sideways that doesn't fit
    /// flows down instead, and one that fits keeps its own layout.
    @Test func turnsToFitANarrowColumn() throws {
        let source = try StateDiagramTests.fixture("state-issue-281-flat")
        let diagram = try StateDiagramTests.read(source)
        let cache = MermaidGraphicCache()
        let natural = try cache.state(diagram, source: source, fonts: Self.fonts).get()
        let down = try cache.state(diagram, source: source, fonts: Self.fonts, direction: .down).get()
        #expect(natural.size.width > down.size.width)
        #expect(try cache.state(diagram, source: source, fonts: Self.fonts, fitting: down.size.width).get() == down)
        #expect(try cache.state(diagram, source: source, fonts: Self.fonts, fitting: natural.size.width + 1).get() == natural)
    }

    /// The width an iPhone's card leaves a diagram on a screen so wide: the
    /// transcript's row insets and the card's own taken off both sides.
    static func column(_ screen: CGFloat) -> CGFloat { screen - 2 * 20 - 2 * 14 }

    /// Columns of the iPhones Kit runs on, at standard zoom: 375 points
    /// (SE, mini), 390 (the narrowest of the rest), and 402 (17 Pro).
    static let columns: [CGFloat] = [375, 390, 402].map(column)

    /// #281's diagram fits an iPhone's column with its text full size:
    /// turned down, its transition texts staggered rather than side by side.
    @Test(arguments: columns)
    func theIssueDiagramFitsAnIPhoneColumn(_ width: CGFloat) throws {
        let source = try StateDiagramTests.fixture("state-issue-281-flat")
        let diagram = try StateDiagramTests.read(source)
        let fitted = try MermaidGraphicCache().state(diagram, source: source, fonts: Self.fonts, fitting: width).get()
        let compact = try StateGraphic.make(diagram, fonts: Self.fonts, direction: .down, compact: true,
                                            budget: LayoutBudget(.seconds(5)))
        #expect(fitted.size.width <= width, "fitted \(fitted.size), compact \(compact.size), column \(width)")
        try Self.expectReadable(diagram, fitted)
    }

    /// #281's diagram can't fit Display Zoom's 320-point screen with its
    /// text full size: its last layer alone is wider. It is turned down
    /// and scrolls, rather than laid out compact and still too wide; so
    /// does any column narrower.
    @Test func aColumnTooNarrowScrollsTheTurnedDiagram() throws {
        let source = try StateDiagramTests.fixture("state-issue-281-flat")
        let diagram = try StateDiagramTests.read(source)
        let cache = MermaidGraphicCache()
        let down = try cache.state(diagram, source: source, fonts: Self.fonts, direction: .down).get()
        #expect(Self.column(320) == 252)
        for width: CGFloat in [Self.column(320), 200, 1] {
            let fitted = try cache.state(diagram, source: source, fonts: Self.fonts, fitting: width).get()
            #expect(fitted == down, "\(width): \(fitted.size)")
            #expect(fitted.size.width > width)
        }
    }

    /// A compact graphic is as readable as any: every part can be pointed
    /// at, nothing is drawn over a state or a label, nothing is outside it,
    /// and no text is cut.
    @Test(arguments: names)
    func aCompactGraphicIsReadable(_ name: String) throws {
        let diagram = try StateDiagramTests.read(StateDiagramTests.fixture(name))
        for direction in [StateDiagram.Direction.down, .up] {
            let graphic = try StateGraphic.make(diagram, fonts: Self.fonts, direction: direction, compact: true,
                                                budget: LayoutBudget(.seconds(5)))
            try Self.expectReadable(diagram, graphic)
        }
    }

    /// Checks graphic as a reader would.
    static func expectReadable(_ diagram: StateDiagram, _ graphic: MermaidGraphic,
                               sourceLocation: SourceLocation = #_sourceLocation) throws {
        let boxes = Self.boxes(graphic)
        let plates = Self.plates(graphic)
        for index in diagram.states.indices {
            let box = try #require(boxes[Part(.state, index)], sourceLocation: sourceLocation)
            #expect(graphic.part(at: CGPoint(x: box.midX, y: box.midY)) == Part(.state, index),
                    sourceLocation: sourceLocation)
        }
        #expect(Set(graphic.parts) == Set(diagram.states.indices.map { Part(.state, $0) }
            + diagram.transitions.indices.map { Part(.transition, $0) }), sourceLocation: sourceLocation)
        let shapes = Array(boxes.values)
        for (i, a) in shapes.enumerated() {
            for b in shapes[(i + 1)...] { #expect(!a.intersects(b), "\(a) and \(b)", sourceLocation: sourceLocation) }
            for plate in plates { #expect(!a.intersects(plate), "\(a) under \(plate)", sourceLocation: sourceLocation) }
        }
        for (i, a) in plates.enumerated() {
            for b in plates[(i + 1)...] { #expect(!a.intersects(b), "\(a) and \(b)", sourceLocation: sourceLocation) }
        }
        let inside = CGRect(origin: .zero, size: graphic.size)
        for element in graphic.elements where !element.extent.isNull {
            #expect(inside.contains(element.extent), "\(element) outside \(graphic.size)", sourceLocation: sourceLocation)
        }
        var drawn: [String] = []
        for case .text(let text, at: _, let role) in graphic.elements where role == .label {
            drawn += text.split(separator: " ").map(String.init)
        }
        let written = diagram.transitions.flatMap { $0.lines.flatMap { $0.split(separator: " ").map(String.init) } }
        #expect(drawn.sorted() == written.sorted(), sourceLocation: sourceLocation)
    }

    @Test func layoutIsDeterministic() throws {
        let source = try StateDiagramTests.fixture("state-issue-281-flat")
        #expect(try Self.make(source).1 == (try Self.make(source).1))
    }

    @Test func givesUpPastItsBudget() throws {
        let diagram = try StateDiagramTests.read(StateDiagramTests.fixture("state-branch-merge-and-long-label"))
        #expect(throws: NotDrawn(reason: "the diagram took too long to lay out")) {
            try StateGraphic.make(diagram, fonts: Self.fonts, direction: .down, budget: LayoutBudget(.zero))
        }
    }

    /// A diagram at the parser's limits lays out whole and readable.
    @Test func laysOutADiagramAtTheLimits() throws {
        let (diagram, graphic) = try Self.make(Self.atTheLimits)
        #expect(diagram.states.count == 60)
        #expect(diagram.transitions.count == 120)
        let boxes = Array(Self.boxes(graphic).values)
        for (i, a) in boxes.enumerated() {
            for b in boxes[(i + 1)...] { #expect(!a.intersects(b)) }
        }
        #expect(graphic.size.width <= LayeredGraphic.maxSide && graphic.size.height <= LayeredGraphic.maxSide)
        #expect(graphic.size.width * graphic.size.height <= LayeredGraphic.maxArea)
    }

    /// Everything drawn, loops and arrowheads included, lies within the
    /// graphic, a margin from its edge, whichever way the diagram flows.
    @Test(arguments: [StateDiagram.Direction.down, .up, .right, .left])
    func everythingDrawnIsInside(_ direction: StateDiagram.Direction) throws {
        let source = """
            stateDiagram-v2
              [*] --> Retrying
              Retrying --> Retrying : again
              Retrying --> Retrying : and again, with a longer reason
              Retrying --> Retrying
              Retrying --> Done : gave up
              Done --> [*]
            """
        for text in try [source] + Self.names.map(StateDiagramTests.fixture) {
            let (_, graphic) = try Self.make(text, direction: direction)
            let inside = CGRect(origin: .zero, size: graphic.size).insetBy(dx: LayeredGraphic.margin - 1.5,
                                                                          dy: LayeredGraphic.margin - 1.5)
            for edge in Self.edges(graphic) {
                for point in edge.points(steps: 32) + [edge.head.tip] {
                    #expect(inside.contains(point), "\(direction): \(edge.part) at \(point) in \(graphic.size)")
                }
            }
            for element in graphic.elements {
                if case .edge = element { continue }
                let rect = element.extent
                if rect.isNull { continue }
                #expect(inside.contains(rect), "\(direction): \(element) in \(graphic.size)")
            }
        }
    }

    /// Loops stacked on one state reach far beside it; even the widest stays
    /// inside the graphic, however finely its curve is followed.
    @Test(arguments: [StateDiagram.Direction.down, .right])
    func manyLoopsOnOneStateStayInside(_ direction: StateDiagram.Direction) throws {
        var lines = ["stateDiagram-v2", "  [*] --> Busy"]
        // 118 loops, with the way in and out: the 120 transitions a diagram may have.
        for index in 0..<118 { lines.append("  Busy --> Busy : again \(index)") }
        lines.append("  Busy --> [*]")
        let (_, graphic) = try Self.make(lines.joined(separator: "\n"), direction: direction)
        let inside = CGRect(origin: .zero, size: graphic.size).insetBy(dx: LayeredGraphic.margin - 1.5,
                                                                      dy: LayeredGraphic.margin - 1.5)
        for edge in Self.edges(graphic) {
            #expect(inside.contains(edge.bounds), "\(direction): \(edge.part) \(edge.bounds) in \(graphic.size)")
            for point in edge.points(steps: 512) {
                #expect(inside.contains(point), "\(direction): \(edge.part) at \(point) in \(graphic.size)")
            }
        }
    }

    /// An edge's bounds are the curve's own: its turning points, not its
    /// control points.
    @Test func boundsFollowTheCurveNotItsControls() {
        let edge = MermaidGraphic.Edge(start: CGPoint(x: 0, y: 0), curves: [
            MermaidGraphic.Curve(control1: CGPoint(x: 0, y: 100), control2: CGPoint(x: 100, y: 100),
                                 end: CGPoint(x: 100, y: 0)),
        ], part: Part(.transition, 0))
        let bounds = edge.bounds
        #expect(abs(bounds.minX) < 0.001 && abs(bounds.maxX - 100) < 0.001)
        #expect(abs(bounds.minY) < 0.001 && abs(bounds.maxY - 75) < 0.001)
    }

    /// A drawing too large for either app to show as an image isn't drawn.
    @Test func refusesADrawingTooLargeToShow() throws {
        var lines = ["stateDiagram-v2", "  direction LR"]
        for index in 0..<59 { lines.append("  S\(index) --> S\(index + 1) : " + String(repeating: "wide ", count: 39)) }
        let diagram = try StateDiagramTests.read(lines.joined(separator: "\n"))
        #expect(throws: NotDrawn(reason: "the diagram is too large to draw")) {
            try StateGraphic.make(diagram, fonts: Self.fonts, direction: .right, budget: LayoutBudget(.seconds(5)))
        }
    }

    /// The texts of loops on one state are stacked beside it, in the loops'
    /// order, beyond the outermost loop, rather than drawn over each other.
    @Test(arguments: [StateDiagram.Direction.down, .up, .right, .left])
    func theTextsOfLoopsOnOneStateAreStacked(_ direction: StateDiagram.Direction) throws {
        let (_, graphic) = try Self.make(Self.stackedLoops, direction: direction)
        let plates = Self.plates(graphic)
        #expect(plates.count == 3)
        for (i, a) in plates.enumerated() {
            for b in plates[(i + 1)...] { #expect(!a.intersects(b), "\(direction): \(a) and \(b)") }
        }
        guard direction == .down else { return }
        let retrying = try #require(Self.boxes(graphic)[Part(.state, 1)])
        let loops = graphic.hits.compactMap { hit -> CGRect? in
            guard [1, 2].contains(hit.part.index), hit.part.target == .transition, case .box(let rect) = hit.shape
            else { return nil }
            return rect
        }
        #expect(loops.count == 2)
        #expect(loops[0].maxY < loops[1].minY)
        #expect(abs(loops[0].minX - loops[1].minX) < 0.01)
        let outermost = try #require(Self.edges(graphic).first { $0.part == Part(.transition, 3) })
        #expect(loops[0].minX > outermost.bounds.maxX)
        #expect(abs((loops[0].minY + loops[1].maxY) / 2 - retrying.midY) < 0.5)
    }

    @Test func describesItselfForVoiceOver() throws {
        #expect(try Self.make(StateDiagramTests.fixture("state-branch-merge-and-long-label")).1.summary
            == "State diagram, 7 states, 10 transitions")
        #expect(try Self.make(StateDiagramTests.fixture("state-descriptions-and-loops")).1.summary
            == "State diagram, Connection, 2 states, 6 transitions")
    }

    /// Loops stacked on one state, with and without text, beside the way
    /// in and out.
    static let stackedLoops = """
        stateDiagram-v2
          [*] --> Retrying
          Retrying --> Retrying : again
          Retrying --> Retrying : and again, with a longer reason
          Retrying --> Retrying
          Retrying --> Done : gave up
          Done --> [*]
        """

    /// 58 states, a start and an end, and 120 transitions: a chain, with a
    /// labeled jump from each state and a few loops.
    static let atTheLimits: String = {
        var lines = ["stateDiagram-v2", "  [*] --> S0"]
        for index in 0..<57 { lines.append("  S\(index) --> S\(index + 1)") }
        for index in 0..<58 { lines.append("  S\(index) --> S\((index * 7 + 3) % 58) : jump \(index)") }
        lines.append("  S57 --> [*]")
        lines.append("  S3 --> S3 : wait")
        lines.append("  S9 --> S9 : wait")
        lines.append("  S20 --> S20 : wait")
        return lines.joined(separator: "\n")
    }()
}
