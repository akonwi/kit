import CoreGraphics
import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

/// State diagrams laid out as graphics (ADR 0092). Every layout passes
/// `GraphicChecks`; the tests here check what is particular to state
/// diagrams and to fitting a column.
struct StateGraphicTests {
    static let fonts = MermaidGraphic.Fonts.system(size: 13)
    /// Every state diagram fixture drawn.
    static let names = StateDiagramTests.drawn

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

    static func edges(_ graphic: MermaidGraphic) -> [MermaidGraphic.Edge] { GraphicChecks.edges(graphic) }

    /// Every fixture, a diagram at the parser's limits, and loops stacked on
    /// one state pass the layout checks every graphic must, in every
    /// direction, standard and compact.
    @Test(arguments: names + ["state-at-the-limits", "state-stacked-loops", "state-loops-and-notes",
                               "state-loop-between-notes", "state-loops-sharing-note-side"])
    func everyLayoutIsReadable(_ name: String) throws {
        let source = switch name {
        case "state-at-the-limits": Self.atTheLimits
        case "state-stacked-loops": Self.stackedLoops
        case "state-loops-and-notes": Self.loopsAndNotes
        case "state-loop-between-notes": Self.loopBetweenNotes
        case "state-loops-sharing-note-side": Self.loopsSharingNoteSide
        default: try StateDiagramTests.fixture(name)
        }
        let diagram = try StateDiagramTests.read(source)
        // The diagram at the limits flows down, so the apps never lay it out
        // sideways, which is too large to draw (see below).
        let directions: [LayeredGraphic.Direction] = name == "state-at-the-limits" ? [.down, .up] : [.down, .up, .right, .left]
        try GraphicChecks.expectEveryLayoutReadable(StateGraphic.graph(diagram), fonts: Self.fonts, name,
                                                    directions: directions)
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

    @Test(arguments: [StateDiagram.Direction.down, .up, .right, .left])
    func loopBetweenNotesUsesAFreeEnd(_ direction: StateDiagram.Direction) throws {
        for (transition, downstream) in [("", false), ("\n[*] --> Retrying", true),
                                         ("\nRetrying --> [*]", false)] {
            let (_, graphic) = try Self.make(Self.loopBetweenNotes + transition, direction: direction)
            let state = try #require(Self.boxes(graphic)[Part(.state, 0)])
            let loop = try #require(Self.edges(graphic).first { $0.part == Part(.transition, 0) })
            let horizontal = direction == .right || direction == .left
            let end = downstream != (direction == .left || direction == .up)
            let side = horizontal ? (end ? state.maxX : state.minX) : (end ? state.maxY : state.minY)
            let offsets = loop.points().map { ((horizontal ? $0.x : $0.y) - side) * (end ? 1 : -1) }
            #expect(offsets.allSatisfy { $0 >= -0.01 })
            #expect((offsets.max() ?? 0) > 10)
        }
    }

    /// A composite state frames the states it holds, under its text, with
    /// its own start and end, flowing its own way when no transition
    /// crosses it; transitions naming it end on its frame.
    /// A note sits across the flow from its state, joined to it: a note
    /// on the left before it, left of it flowing down or up and above it
    /// flowing sideways, and one on the right after it.
    @Test(arguments: [StateDiagram.Direction.down, .up, .right, .left])
    func notesSitBesideTheirStates(_ direction: StateDiagram.Direction) throws {
        let (diagram, graphic) = try Self.make(StateDiagramTests.fixture("state-notes-beside-their-states"),
                                               direction: direction)
        let boxes = Self.boxes(graphic)
        let notes = GraphicChecks.notes(StateGraphic.graph(diagram), graphic)
        let sideways = direction == .right || direction == .left
        for (index, note) in diagram.notes.enumerated() {
            let state = try #require(boxes[Part(.state, note.state)])
            let box = try #require(notes[Part(.note, index)])
            let (from, to) = note.side == .left ? (box, state) : (state, box)
            if sideways {
                #expect(from.maxY < to.minY && box.minX < state.maxX && state.minX < box.maxX, "\(direction) \(note.side)")
            } else {
                #expect(from.maxX < to.minX && box.minY < state.maxY && state.minY < box.maxY, "\(direction) \(note.side)")
            }
        }
        #expect(graphic.summary == "State diagram, 2 states, 4 transitions, 2 notes")
    }

    /// A fork and a join are bars across the flow, upright flowing
    /// sideways, and count as states; a choice is a diamond with no text.
    @Test(arguments: [StateDiagram.Direction.down, .right])
    func forksJoinsAndChoicesHaveTheirShapes(_ direction: StateDiagram.Direction) throws {
        let (_, graphic) = try Self.make(StateDiagramTests.fixture("state-fork-and-join"), direction: direction)
        let bars = graphic.elements.compactMap { element -> CGRect? in
            if case .node(.bar, let rect) = element { return rect }
            return nil
        }
        #expect(bars.count == 2)
        for bar in bars {
            #expect(direction == .down ? bar.width > bar.height * 5 : bar.height > bar.width * 5, "\(bar)")
        }
        #expect(graphic.summary == "State diagram, 5 states, 7 transitions")
        let (_, choice) = try Self.make(StateDiagramTests.fixture("state-choice-branches"))
        let diamonds = choice.elements.compactMap { element -> CGRect? in
            if case .node(.diamond, let rect) = element { return rect }
            return nil
        }
        #expect(diamonds.map(\.size) == [CGSize(width: LayeredGraphic.choiceSize, height: LayeredGraphic.choiceSize)])
        #expect(!GraphicChecks.words(choice, .node).contains("Check"))
    }

    @Test func aCompositeStateFramesWhatItHolds() throws {
        let (diagram, graphic) = try Self.make(StateDiagramTests.fixture("state-composite-nested"))
        let graph = StateGraphic.graph(diagram)
        #expect(graph.groups.map(\.part) == [Part(.state, 2), Part(.state, 4)])
        #expect(GraphicChecks.words(graphic, .group) == ["Doing", "the", "work", "Running"])
        let frames = GraphicChecks.frames(graph, graphic)
        let active = try #require(frames[0]), running = try #require(frames[1])
        #expect(active.contains(running))
        let boxes = Self.boxes(graphic)
        for (index, state) in diagram.states.enumerated() where !state.composite {
            let box = try #require(boxes[Part(.state, index)], "state \(index)")
            let holder = state.parent == 4 ? running : state.parent == 2 ? active : nil
            if let holder {
                #expect(holder.contains(box), "state \(index) inside its frame")
            } else {
                #expect(!active.intersects(box), "state \(index) outside the frame")
            }
        }
        // Active flows right, as its block says: Running's start, Running
        // and its end run left to right.
        let start = try #require(boxes[Part(.state, 3)]), end = try #require(boxes[Part(.state, 10)])
        #expect(start.maxX < running.minX && abs(start.midY - running.midY) < 1)
        #expect(running.maxX < end.minX)
        // Idle --> Active ends on Active's frame.
        let entering = try #require(Self.edges(graphic).first { $0.part == Part(.transition, 1) })
        #expect(abs(entering.head.tip.y - active.minY) < 1)

        let inward = "stateDiagram-v2\n  state Busy {\n    Work\n  }\n  Busy --> Work"
        #expect(throws: NotDrawn(reason: "a transition joins a composite state to a state it holds")) {
            try Self.make(inward)
        }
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

    @Test(arguments: [("state-composite-nested", 252.0, false), ("state-concurrent-regions", 252.0, true),
                      ("state-regions-flowing-across", 252.0, true), ("state-regions-entered-from-outside", 252.0, false)])
    func nestedStatesFitANarrowCard(_ name: String, _ width: CGFloat, _ stacked: Bool) throws {
        let source = try StateDiagramTests.fixture(name)
        let diagram = try StateDiagramTests.read(source)
        let cache = MermaidGraphicCache(limit: .seconds(30))
        let budget = LayoutBudget(.seconds(5))
        let natural = try cache.graphic(.state(diagram), source: source, fonts: Self.fonts, budget: budget).result.get()
        let fitted = try cache.graphic(.state(diagram), source: source, fonts: Self.fonts, fitting: width,
                                       budget: budget).result.get()
        let wide = try cache.graphic(.state(diagram), source: source, fonts: Self.fonts, fitting: natural.size.width,
                                     budget: budget).result.get()
        #expect(wide == natural)
        #expect(natural.size.width > width)
        #expect(fitted.size.width <= width, "\(name): \(natural.size) -> \(fitted.size)")
        let graph = StateGraphic.graph(diagram)
        GraphicChecks.expectReadable(graph, fitted, "\(name) fitted to \(width)")
        if stacked {
            let frames = fitted.elements.compactMap { if case .region(let rect) = $0 { rect } else { nil } }
                .sorted { $0.minY < $1.minY }
            #expect(frames.count == graph.groups.filter(\.region).count)
            for (above, below) in zip(frames, frames.dropFirst()) {
                #expect(above.maxY < below.minY)
            }
        }
    }

    /// On a narrow column, a diagram flowing sideways that doesn't fit
    /// flows down instead, and one that fits keeps its own layout.
    @Test func turnsToFitANarrowColumn() throws {
        let source = try StateDiagramTests.fixture("state-issue-281-flat")
        let diagram = try StateDiagramTests.read(source)
        let cache = MermaidGraphicCache(limit: .seconds(30))
        let natural = try cache.graphic(.state(diagram), source: source, fonts: Self.fonts).get()
        let down = try cache.graphic(.state(diagram), source: source, fonts: Self.fonts, direction: .down).get()
        #expect(natural.size.width > down.size.width)
        #expect(try cache.graphic(.state(diagram), source: source, fonts: Self.fonts, fitting: down.size.width).get() == down)
        #expect(try cache.graphic(.state(diagram), source: source, fonts: Self.fonts, fitting: natural.size.width + 1).get() == natural)
    }

    /// A layout is found without laying it out only once it has been laid
    /// out for the same width, so a card can draw it at once or lay it out
    /// in the background.
    @Test func findsALayoutOnlyOnceLaidOut() throws {
        let source = try StateDiagramTests.fixture("state-issue-281-flat")
        let diagram = try StateDiagramTests.read(source)
        let cache = MermaidGraphicCache(limit: .seconds(30))
        #expect(cache.cached(source: source, fonts: Self.fonts, fitting: 300) == nil)
        let fitted = cache.graphic(.state(diagram), source: source, fonts: Self.fonts, fitting: 300)
        let found = try #require(cache.cached(source: source, fonts: Self.fonts, fitting: 300))
        #expect(found.result == fitted)
        #expect(found.retry == nil)
        #expect(cache.cached(source: source, fonts: Self.fonts, fitting: 301) == nil)
        #expect(cache.cached(source: source, fonts: Self.fonts, fitting: nil) == nil)
        let natural = cache.graphic(.state(diagram), source: source, fonts: Self.fonts, fitting: nil)
        #expect(natural == cache.graphic(.state(diagram), source: source, fonts: Self.fonts))
        #expect(cache.cached(source: source, fonts: Self.fonts, fitting: nil)?.result == natural)
    }

    /// A layout that ran out of time is shown as not drawn, and says when it
    /// may be laid out again, so a card can try it again then.
    @Test func aLayoutThatRanOutOfTimeSaysWhenToTryAgain() throws {
        let source = try StateDiagramTests.fixture("state-issue-281-flat")
        let diagram = try StateDiagramTests.read(source)
        let cache = MermaidGraphicCache(limit: .seconds(30))
        let before = ContinuousClock.now
        let laidOut = cache.graphic(.state(diagram), source: source, fonts: Self.fonts, budget: LayoutBudget(.zero))
        #expect(laidOut.result == .failure(LayoutBudget.overrun))
        #expect(laidOut.retry != nil)
        let found = try #require(cache.cached(source: source, fonts: Self.fonts, fitting: nil))
        #expect(found.result == .failure(LayoutBudget.overrun))
        let retry = try #require(found.retry)
        #expect(retry >= before + MermaidGraphicCache.overrunRetry)
        #expect(retry <= ContinuousClock.now + MermaidGraphicCache.overrunRetry)
    }

    /// A fitted layout that stands in for one that ran out of time is tried
    /// again when that one may be.
    @Test func aStandInForALayoutThatRanOutOfTimeIsTriedAgain() throws {
        let source = try StateDiagramTests.fixture("state-issue-281-flat")
        let diagram = try StateDiagramTests.read(source)
        let cache = MermaidGraphicCache(limit: .seconds(30))
        // Laid out as its source asks, in time; then fitting a column, the
        // turned and compact layouts run out of time.
        let natural = try cache.graphic(.state(diagram), source: source, fonts: Self.fonts).get()
        let fitted = cache.graphic(.state(diagram), source: source, fonts: Self.fonts, fitting: natural.size.width / 2,
                                 budget: LayoutBudget(.zero))
        #expect(fitted.result == .success(natural))
        #expect(fitted.retry != nil)
        let found = try #require(cache.cached(source: source, fonts: Self.fonts, fitting: natural.size.width / 2))
        #expect(found.retry != nil)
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
        // Check the fitted geometry independently of the rendering deadline.
        let fitted = try MermaidGraphicCache().graphic(.state(diagram), source: source, fonts: Self.fonts, fitting: width,
                                                       budget: LayoutBudget(.seconds(5))).result.get()
        let compact = try StateGraphic.make(diagram, fonts: Self.fonts, direction: .down, compact: true,
                                            budget: LayoutBudget(.seconds(5)))
        #expect(fitted.size.width <= width, "fitted \(fitted.size), compact \(compact.size), column \(width)")
        GraphicChecks.expectReadable(StateGraphic.graph(diagram), fitted, "fitted to \(width)")
    }

    /// #281's diagram can't fit Display Zoom's 320-point screen with its
    /// text full size: its last layer alone is wider. It is turned down
    /// and scrolls, rather than laid out compact and still too wide; so
    /// does any column narrower.
    @Test func aColumnTooNarrowScrollsTheTurnedDiagram() throws {
        let source = try StateDiagramTests.fixture("state-issue-281-flat")
        let diagram = try StateDiagramTests.read(source)
        let cache = MermaidGraphicCache(limit: .seconds(30))
        let down = try cache.graphic(.state(diagram), source: source, fonts: Self.fonts, direction: .down).get()
        #expect(Self.column(320) == 252)
        for width: CGFloat in [Self.column(320), 200, 1] {
            let fitted = try cache.graphic(.state(diagram), source: source, fonts: Self.fonts, fitting: width).get()
            #expect(fitted == down, "\(width): \(fitted.size)")
            #expect(fitted.size.width > width)
        }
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

    /// The diagram at the limits that `everyLayoutIsReadable` checks is at
    /// the parser's limits. Turned sideways, its chain of 58 states is too
    /// long to draw, and it says so rather than drawing part of it.
    @Test func theDiagramAtTheLimitsIsAtTheLimits() throws {
        let diagram = try StateDiagramTests.read(Self.atTheLimits)
        #expect(diagram.states.count == 60)
        #expect(diagram.transitions.count == 120)
        #expect(throws: NotDrawn(reason: "the diagram is too large to draw")) {
            try StateGraphic.make(diagram, fonts: Self.fonts, direction: .right, budget: LayoutBudget(.seconds(5)))
        }
    }

    /// Loops on one state are drawn one after another along its side, in
    /// their order: each leaves and enters it at its own points, so their
    /// arrowheads land apart, and reaches out level with its own text,
    /// which sits just beyond it. The texts are stacked, not drawn over
    /// each other.
    @Test(arguments: [StateDiagram.Direction.down, .up, .right, .left])
    func theTextsOfLoopsOnOneStateAreStacked(_ direction: StateDiagram.Direction) throws {
        let (_, graphic) = try Self.make(Self.stackedLoops, direction: direction)
        let plates = GraphicChecks.plates(graphic)
        #expect(plates.count == 3)
        for (i, a) in plates.enumerated() {
            for b in plates[(i + 1)...] { #expect(!a.intersects(b), "\(direction): \(a) and \(b)") }
        }
        let loops = (1...3).compactMap { index in Self.edges(graphic).first { $0.part == Part(.transition, index) } }
        #expect(loops.count == 3)
        for (i, a) in loops.enumerated() {
            for b in loops[(i + 1)...] {
                let apart = hypot(a.head.tip.x - b.head.tip.x, a.head.tip.y - b.head.tip.y)
                #expect(apart >= MermaidGraphic.headWidth, "\(direction): \(a.part) and \(b.part) land \(apart) apart")
            }
        }
        guard direction == .down else { return }
        let texts = graphic.hits.compactMap { hit -> CGRect? in
            guard [1, 2].contains(hit.part.index), hit.part.target == .transition, case .box(let rect) = hit.shape
            else { return nil }
            return rect
        }
        #expect(texts.count == 2)
        #expect(texts[0].maxY < texts[1].minY)
        #expect(abs(texts[0].minX - texts[1].minX) < 0.01)
        for (text, loop) in zip(texts, loops) {
            let furthest = try #require(loop.points(steps: 40).max { $0.x < $1.x })
            #expect(abs(furthest.y - text.midY) < 1, "\(loop.part) reaches out at \(furthest), its text at \(text)")
            #expect(text.minX > furthest.x && text.minX - furthest.x < 10, "\(loop.part): \(furthest), \(text)")
        }
        #expect(loops[0].head.tip.y < loops[1].head.tip.y && loops[1].head.tip.y < loops[2].head.tip.y)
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

    @Test func describesItselfForVoiceOver() throws {
        #expect(try Self.make(StateDiagramTests.fixture("state-branch-merge-and-long-label")).1.summary
            == "State diagram, 7 states, 10 transitions")
        #expect(try Self.make(StateDiagramTests.fixture("state-descriptions-and-loops")).1.summary
            == "State diagram, Connection, 2 states, 6 transitions")
        #expect(try Self.make(StateDiagramTests.fixture("state-composite-nested")).1.summary
            == "State diagram, 6 states, 2 of them composite, 11 transitions")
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

    /// A loop on states with a note on one side of them: after, so the
    /// loop goes before, and before. A single loop spans its state's
    /// middle, where a note's line leaves.
    static let loopsAndNotes = """
        stateDiagram-v2
          [*] --> Retrying
          Retrying --> Retrying : again
          Retrying --> Waiting : gave up
          Waiting --> Waiting : poll
          Waiting --> [*]
          note right of Retrying : tries the job again
          note left of Waiting : until someone answers
        """

    static let loopBetweenNotes = """
        stateDiagram-v2
          Retrying --> Retrying : retry
          note left of Retrying : Left note
          note right of Retrying : Right note
        """

    /// Both ends along the flow are occupied. Keep the note connector clear
    /// even when the loops take several bands beside the state.
    static let loopsSharingNoteSide = loopBetweenNotes + """

          [*] --> Retrying
          Retrying --> Retrying : wait a little longer
          Retrying --> Retrying
          Retrying --> [*]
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
