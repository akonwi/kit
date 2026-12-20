import CoreGraphics
import Foundation
@testable import KitMermaid
@testable import KitMermaidScene
import Testing

/// Sequence diagrams laid out as graphics (ADR 0092).
struct SequenceGraphicTests {
    static let fonts = MermaidGraphic.Fonts.system(size: 13)

    /// Every sequence diagram fixture the graphic draws, by name.
    static let names: [String] = {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: FlowchartDiagramTests.shared.path)) ?? []
        return files.filter { $0.hasPrefix("sequence-") && $0.hasSuffix(".mmd") }
            .map { String($0.dropLast(4)) }
            .filter { name in
                guard let source = try? FlowchartDiagramTests.fixture(name),
                      case .success = SequenceDiagram.read(source) else { return false }
                return true
            }
            .sorted()
    }()

    /// Every kind of statement the graphic draws, nested.
    static let everything = """
    sequenceDiagram
      title Checkout
      autonumber
      actor U as User
      participant K as Kit
      participant S as Server
      U->>K: ask for the plan<br/>with details
      Note right of K: thinks about it
      loop every minute
        K->>S: poll
        S-->>K: status
      end
      alt ready
        K->>U: answer
      else failed
        K-xU: error
      end
      rect rgb(191, 223, 255)
      K->>K: tidy up
      rect rgba(255, 0, 0, 0.1)
      K-)S: report
      end
      end
      par
        U<<->>K: both ways
      and in the background
        S--)K: later
      end
      Note over U,K: done
    """

    /// Every fixture and a diagram of every kind of statement pass the
    /// checks every sequence graphic must, standard and compact.
    @Test(arguments: names + ["sequence-everything"])
    func everyLayoutIsReadable(_ name: String) throws {
        let source = name == "sequence-everything" ? Self.everything : try FlowchartDiagramTests.fixture(name)
        for compact in [false, true] {
            let (diagram, graphic) = try Self.make(source, compact: compact)
            SequenceChecks.expectReadable(diagram, graphic, "\(name)\(compact ? " compact" : "")")
        }
    }

    /// The parts are the terminal's: participants in the order the source
    /// names them, and messages, notes and blocks by their statements among
    /// the events the terminal's parser reads.
    @Test(arguments: names) func numbersPartsAsTheTerminal(_ name: String) throws {
        let source = try FlowchartDiagramTests.fixture(name)
        let parts = Mermaid.read(source)
        let terminal = try Sequence.parse(parts.body, title: parts.title)
        let (diagram, _) = try Self.make(source)
        #expect(diagram.participants.map(\.id) == terminal.participants.map(\.id), "\(name)")
        var kinds: [Int: Sequence.Kind] = [:]
        for step in diagram.steps {
            switch step {
            case .message(let message): kinds[message.event] = .message
            case .note(let note): kinds[note.event] = .note
            case .open(let section): kinds[section.event] = .open
            case .divider(let section): kinds[section.event] = .divider
            default: break
            }
        }
        for (index, event) in terminal.events.enumerated() where event.kind != .close {
            #expect(kinds[index] == event.kind, "\(name): event \(index)")
        }
    }

    /// A refused sequence diagram is refused for the terminal's reason.
    @Test func refusesAsTheTerminal() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: FlowchartDiagramTests.shared.path)
        for file in files where file.hasPrefix("sequence-") && file.hasSuffix(".mmd") {
            let name = String(file.dropLast(4))
            guard case .failure(let notDrawn)? = SequenceDiagram.read(try FlowchartDiagramTests.fixture(name)) else { continue }
            #expect(try FlowchartDiagramTests.refusal(name) == notDrawn, "\(file)")
        }
    }

    /// Text is kept whole and broken where `<br/>` breaks it, not cut.
    @Test func keepsTextWhole() throws {
        let long = String(repeating: "word ", count: 30).trimmingCharacters(in: .whitespaces)
        let (_, graphic) = try Self.make("sequenceDiagram\n  A->>B: \(long)\n  Note over A: one<br/>two")
        #expect(GraphicChecks.words(graphic, .message).joined(separator: " ") == long)
        #expect(GraphicChecks.words(graphic, .note) == ["one", "two"])
    }

    /// Each message's number sits on a badge where it leaves its sender's
    /// lifeline.
    @Test func numbersSitWhereMessagesLeave() throws {
        let (diagram, graphic) = try Self.make("sequenceDiagram\n  autonumber 10 5\n  A->>B: one\n  B-->>A: two\n  A->>A")
        #expect(GraphicChecks.words(graphic, .number) == ["10", "15", "20"])
        let lifelines = SequenceChecks.lifelines(diagram, graphic)
        let badges = graphic.elements.compactMap { element -> CGRect? in
            if case .badge(let rect) = element { return rect }
            return nil
        }
        #expect(badges.map(\.midX) == [lifelines[0], lifelines[1], lifelines[0]])
    }

    /// An activation is a bar on its lifeline from the arrow that starts it
    /// to the one that ends it; one inside another is stepped right by half
    /// a bar, and arrows stop at the bars' edge.
    @Test func activationsAreBarsOnTheLifelines() throws {
        let (diagram, graphic) = try Self.make("""
        sequenceDiagram
          A->>+B: ask
          A->>+B: again
          B-->>-A: one
          B-->>-A: two
        """)
        let lifelines = SequenceChecks.lifelines(diagram, graphic)
        let width = SequenceGraphic.activationWidth
        let bars = graphic.elements.compactMap { element -> CGRect? in
            if case .activation(let rect) = element { return rect }
            return nil
        }
        let arrows = GraphicChecks.edges(graphic)
        #expect(bars.map(\.minX) == [lifelines[1] - width / 2, lifelines[1]])
        #expect(bars[0].minY == arrows[0].head.tip.y && bars[0].maxY == arrows[3].start.y)
        #expect(bars[1].minY == arrows[1].head.tip.y && bars[1].maxY == arrows[2].start.y)
        #expect(arrows.map(\.head.tip.x) == [lifelines[1] - width / 2, lifelines[1] - width / 2, lifelines[0], lifelines[0]])
        #expect(arrows.map(\.start.x) == [lifelines[0], lifelines[0], lifelines[1] - width / 2, lifelines[1] - width / 2])
    }

    /// Deeply nested activations, and a loop from them, keep clear of the
    /// next participant and of what their block frames.
    @Test func deepActivationsKeepTheirColumn() throws {
        let deep = (0..<8).map { _ in "  A->>+A: again" }.joined(separator: "\n")
        let source = "sequenceDiagram\n  participant A\n  participant B\n  loop many\n" + deep
            + "\n  A->>B: on\n  activate B\n  activate B\n  end"
        let (diagram, graphic) = try Self.make(source)
        SequenceChecks.expectReadable(diagram, graphic, "deep")
        let lifelines = SequenceChecks.lifelines(diagram, graphic)
        let bars = graphic.elements.compactMap { element -> CGRect? in
            if case .activation(let rect) = element { return rect }
            return nil
        }
        let left = bars.filter { $0.midX < lifelines[1] - SequenceGraphic.activationWidth }
        #expect(left.count == 8 && left.allSatisfy { $0.maxX < lifelines[1] - SequenceGraphic.activationWidth / 2 - 10 })
        let frame = graphic.elements.compactMap { element -> CGRect? in
            if case .frame(let rect) = element { return rect }
            return nil
        }.first ?? .null
        #expect(bars.allSatisfy { frame.contains(CGRect(x: $0.minX, y: frame.midY, width: $0.width, height: 1)) })
    }

    /// An actor is a figure above and below its lifeline, its name under
    /// each; a participant is a box with its name in it.
    @Test func actorsAreFigures() throws {
        let (_, graphic) = try Self.make("sequenceDiagram\n  actor U as User\n  participant K as Kit\n  U->>K: ask")
        let figures = graphic.elements.filter { if case .node(.actor, _) = $0 { true } else { false } }
        let boxes = graphic.elements.filter { if case .node(.box, _) = $0 { true } else { false } }
        #expect(figures.count == 2)
        #expect(boxes.count == 2)
        #expect(GraphicChecks.words(graphic, .node) == ["User", "User", "Kit", "Kit"])
    }

    /// A `rect` block is a band tinted with the theme hue nearest its
    /// color, or the neutral tint for a gray or a color that can't be read,
    /// and a band inside another is drawn over it.
    @Test func bandsTakeTheNearestHue() throws {
        let source = """
        sequenceDiagram
          rect rgb(191, 223, 255)
          A->>B: one
          rect rgba(255, 0, 0, 0.1)
          A->>B: two
          end
          end
          rect #0f0
          A->>B: three
          end
          rect rgb(128, 128, 128)
          A->>B: four
          end
          rect mystery
          A->>B: five
          end
          rect rgb(0, 128, 0)
          end
        """
        let (_, graphic) = try Self.make(source)
        let bands = graphic.elements.compactMap { element -> (MermaidGraphic.Hue?, Int)? in
            if case .band(_, let hue, let depth) = element { return (hue, depth) }
            return nil
        }
        #expect(bands.map(\.0) == [.blue, .green, nil, nil, .green, .red])
        #expect(bands.map(\.1) == [0, 0, 0, 0, 0, 1])
        // An empty band is still drawn, as tall as its padding.
        let empty = graphic.elements.compactMap { element -> CGRect? in
            if case .band(let rect, .green, _) = element { return rect }
            return nil
        }.last
        #expect(empty?.height == SequenceGraphic.bandPadding * 2)
    }

    @Test func readsCSSColors() {
        typealias Color = SequenceDiagram.Color
        #expect(Color("rgb(255, 0, 0)") == Color(red: 1, green: 0, blue: 0))
        #expect(Color("RGBA(0,255,0,0.5)") == Color(red: 0, green: 1, blue: 0))
        #expect(Color("rgb(100% 0% 100%)") == Color(red: 1, green: 0, blue: 1))
        #expect(Color("#00f") == Color(red: 0, green: 0, blue: 1))
        #expect(Color("#0000ff80") == Color(red: 0, green: 0, blue: 1))
        #expect(Color("Aqua") == Color(red: 0, green: 1, blue: 1))
        #expect(Color("rgb(1, 2)") == nil)
        #expect(Color("rgbjunk(255, 0, 0)") == nil)
        #expect(Color("#f00z") == nil)
        #expect(Color("#ff0000zz") == nil)
        #expect(Color("#+fffff") == nil)
        #expect(Color("rgba(255, 0, 0, garbage)") == nil)
        #expect(Color("#12") == nil)
        #expect(Color("transparent-ish") == nil)
    }

    @Test func summarizesForVoiceOver() throws {
        let (_, graphic) = try Self.make(Self.everything)
        #expect(graphic.summary == "Sequence diagram, Checkout, 3 participants, 9 messages, 2 notes, 3 blocks")
    }

    static func make(_ source: String, compact: Bool = false) throws -> (SequenceDiagram, MermaidGraphic) {
        guard case .success(let diagram)? = SequenceDiagram.read(source) else {
            throw NotDrawn(reason: "not a drawn sequence diagram")
        }
        let graphic = try SequenceGraphic.make(diagram, fonts: fonts, compact: compact, budget: LayoutBudget(.seconds(5)))
        return (diagram, graphic)
    }
}

/// What every sequence graphic must be, as a reader sees it.
enum SequenceChecks {
    static let fonts = SequenceGraphicTests.fonts

    /// Each participant's lifeline's x, from where it is pointed at.
    static func lifelines(_ diagram: SequenceDiagram, _ graphic: MermaidGraphic) -> [CGFloat] {
        diagram.participants.indices.map { index in
            for hit in graphic.hits where hit.part == Part(.participant, index) {
                if case .line(let points) = hit.shape, let first = points.first { return first.x }
            }
            return .nan
        }
    }

    /// Each line of text and where it's drawn.
    static func texts(_ graphic: MermaidGraphic) -> [(text: String, rect: CGRect, role: MermaidGraphic.TextRole)] {
        graphic.elements.compactMap { element in
            guard case .text(let text, let point, let role) = element else { return nil }
            let font = fonts.font(role)
            let width = GraphicText.width(text, font), height = GraphicText.lineHeight(font)
            return (text, CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height), role)
        }
    }

    /// The parts the diagram has.
    static func parts(_ diagram: SequenceDiagram) -> Set<Part> {
        var parts = Set(diagram.participants.indices.map { Part(.participant, $0) })
        for step in diagram.steps {
            switch step {
            case .message(let message): parts.insert(Part(.message, message.event))
            case .note(let note): parts.insert(Part(.note, note.event))
            case .open(let section): parts.insert(Part(.block, section.event))
            default: break
            }
        }
        return parts
    }

    static func expectReadable(_ diagram: SequenceDiagram, _ graphic: MermaidGraphic, _ label: String,
                               sourceLocation: SourceLocation = #_sourceLocation) {
        let bounds = CGRect(origin: .zero, size: graphic.size)
        let texts = texts(graphic)
        let lifelines = lifelines(diagram, graphic)

        // Every part is drawn and can be pointed at.
        #expect(Set(graphic.parts) == parts(diagram), "\(label): parts", sourceLocation: sourceLocation)
        for part in parts(diagram) {
            let reached = graphic.hits.contains { hit in
                guard hit.part == part else { return false }
                switch hit.shape {
                case .box(let rect): return graphic.part(at: CGPoint(x: rect.midX, y: rect.midY)) == part
                case .sector: return false
                case .line(let points):
                    return MermaidGraphic.Edge(start: points[0], curves: zip(points, points.dropFirst()).map {
                        MermaidGraphic.Curve.straight(from: $0, to: $1)
                    }, part: part).points().contains { graphic.part(at: $0) == part }
                }
            }
            #expect(reached, "\(label): \(part) can't be pointed at", sourceLocation: sourceLocation)
        }

        // Nothing is cut off.
        for element in graphic.elements {
            let extent = element.extent
            if !extent.isNull, !bounds.insetBy(dx: -0.5, dy: -0.5).contains(extent) {
                Issue.record("\(label): \(element) outside \(bounds)", sourceLocation: sourceLocation)
            }
        }
        for text in texts where !bounds.insetBy(dx: -0.5, dy: -0.5).contains(text.rect) {
            Issue.record("\(label): \"\(text.text)\" outside \(bounds)", sourceLocation: sourceLocation)
        }

        // No text sits over other text, over a line, or partly over a
        // filled shape: text is wholly inside the shape it's on, or clear
        // of it. A line under a shape is hidden by it.
        let filled = graphic.elements.compactMap { element -> CGRect? in
            switch element {
            case .note(let rect), .tag(let rect), .badge(let rect), .node(_, let rect): rect
            default: nil
            }
        }
        for (index, text) in texts.enumerated() {
            let inner = text.rect.insetBy(dx: 0.5, dy: 0.5)
            for other in texts[(index + 1)...] where inner.intersects(other.rect.insetBy(dx: 0.5, dy: 0.5)) {
                Issue.record("\(label): \"\(text.text)\" over \"\(other.text)\"", sourceLocation: sourceLocation)
            }
            for shape in filled where inner.intersects(shape) && !shape.insetBy(dx: -0.5, dy: -0.5).contains(text.rect) {
                Issue.record("\(label): \"\(text.text)\" partly over a shape at \(shape)", sourceLocation: sourceLocation)
            }
            let container = filled.first { $0.insetBy(dx: -0.5, dy: -0.5).contains(text.rect) }
            // An activation is under the shapes text sits in, so only loose
            // text must stay clear of it.
            for element in graphic.elements where container == nil {
                if case .activation(let bar) = element, inner.intersects(bar) {
                    Issue.record("\(label): \"\(text.text)\" over an activation at \(bar)", sourceLocation: sourceLocation)
                }
            }
            for element in graphic.elements {
                let points: [CGPoint]
                switch element {
                case .edge(let edge): points = edge.points(steps: 24)
                case .lifeline(let from, let to), .divider(let from, let to): points = sample(from, to)
                case .frame(let rect):
                    let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                                   CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
                    points = (0..<4).flatMap { sample(corners[$0], corners[($0 + 1) % 4]) }
                default: continue
                }
                if let point = points.first(where: { inner.contains($0) && !(container?.contains($0) ?? false) }) {
                    Issue.record("\(label): \"\(text.text)\" over a line at \(point)", sourceLocation: sourceLocation)
                }
            }
        }

        // Each participant is drawn above and below its lifeline, centered
        // on it.
        for index in diagram.participants.indices {
            let boxes = graphic.hits.compactMap { hit -> CGRect? in
                guard hit.part == Part(.participant, index), case .box(let rect) = hit.shape else { return nil }
                return rect
            }
            #expect(boxes.count == 2 && boxes.allSatisfy { abs($0.midX - lifelines[index]) < 0.01 },
                    "\(label): participant \(index) at \(boxes)", sourceLocation: sourceLocation)
        }

        // Each message runs from its sender's lifeline to its receiver's,
        // or the edge of their activations, down the diagram in the order
        // the source gives them; each block
        // frames what it holds, and its frame sits inside the blocks
        // holding it.
        let edges = GraphicChecks.edges(graphic)
        let width = SequenceGraphic.activationWidth
        var active = Array(repeating: 0, count: diagram.participants.count)
        /// Where a participant's lifeline, or its open activations, end on
        /// one side.
        func edge(_ index: Int, open: Int, right: Bool) -> CGFloat {
            if open == 0 { return lifelines[index] }
            return right ? lifelines[index] + CGFloat(open) * width / 2 : lifelines[index] - width / 2
        }
        var lastY = -CGFloat.infinity
        var open: [CGRect] = []
        func frame(_ event: Int) -> CGRect? {
            for hit in graphic.hits where hit.part == Part(.block, event) {
                if case .line(let points) = hit.shape, points.count == 5 {
                    return CGRect(x: points[0].x, y: points[0].y, width: points[2].x - points[0].x,
                                  height: points[2].y - points[0].y)
                }
            }
            return nil
        }
        func inside(_ rect: CGRect, _ what: String) {
            for outer in open where !outer.insetBy(dx: -0.5, dy: -0.5).contains(rect) {
                Issue.record("\(label): \(what) at \(rect) outside its block at \(outer)", sourceLocation: sourceLocation)
            }
        }
        for (at, step) in diagram.steps.enumerated() {
            switch step {
            case .message(let message):
                let part = Part(.message, message.event)
                guard let line = edges.first(where: { $0.part == part }) else {
                    Issue.record("\(label): \(part) has no line", sourceLocation: sourceLocation)
                    continue
                }
                // The activations it starts on its receiver, which it stops
                // at too.
                var opening = 0
                for next in diagram.steps[(at + 1)...] {
                    if case .activate(let index) = next {
                        if index == message.to { opening += 1 }
                    } else if case .deactivate = next {
                        continue
                    } else {
                        break
                    }
                }
                let a = lifelines[message.from], b = lifelines[message.to]
                let rightward = message.from == message.to || b > a
                let tip = edge(message.to, open: active[message.to] + opening, right: message.from == message.to || !rightward)
                #expect(abs(line.head.tip.x - tip) < 0.01,
                        "\(label): \(part) ends at \(line.head.tip), not \(tip)", sourceLocation: sourceLocation)
                let badge = graphic.hits.compactMap { hit -> CGRect? in
                    guard hit.part == part, case .box(let rect) = hit.shape, message.number != nil,
                          abs(rect.midX - a) < 0.01 else { return nil }
                    return rect
                }.first?.width ?? 0
                let leaves = edge(message.from, open: active[message.from], right: rightward)
                let start = rightward ? max(a + badge / 2, leaves) : min(a - badge / 2, leaves)
                #expect(abs(line.start.x - start) < 0.01,
                        "\(label): \(part) starts at \(line.start), not \(start)", sourceLocation: sourceLocation)
                let edge = line
                #expect(edge.start.y > lastY, "\(label): \(part) above what comes before it", sourceLocation: sourceLocation)
                lastY = edge.start.y
                inside(edge.bounds, "\(part)")
            case .note(let note):
                let part = Part(.note, note.event)
                for hit in graphic.hits where hit.part == part {
                    if case .box(let rect) = hit.shape {
                        #expect(rect.minY > lastY, "\(label): \(part) above what comes before it",
                                sourceLocation: sourceLocation)
                        lastY = rect.minY
                        inside(rect, "\(part)")
                    }
                }
            case .open(let section):
                guard let rect = frame(section.event) else {
                    Issue.record("\(label): block \(section.event) has no frame", sourceLocation: sourceLocation)
                    open.append(.null)
                    continue
                }
                inside(rect, "block \(section.event)")
                #expect(rect.minY > lastY, "\(label): block \(section.event) above what comes before it",
                        sourceLocation: sourceLocation)
                lastY = rect.minY
                open.append(rect)
            case .close:
                if let rect = open.popLast() { lastY = max(lastY, rect.maxY) }
            case .activate(let index):
                active[index] += 1
            case .deactivate(let index):
                active[index] -= 1
            case .divider, .band, .bandEnd:
                break
            }
        }

        // Each activation is a bar on its lifeline, stepped right by half its
        // width for each it's inside.
        let bars = graphic.elements.compactMap { element -> CGRect? in
            if case .activation(let rect) = element { return rect }
            return nil
        }
        let started = diagram.steps.count { if case .activate = $0 { true } else { false } }
        #expect(bars.count == started, "\(label): \(bars.count) activations drawn, not \(started)",
                sourceLocation: sourceLocation)
        for bar in bars {
            let placed = lifelines.contains { lifeline in
                let step = (bar.minX - (lifeline - width / 2)) / (width / 2)
                return step > -0.01 && abs(step - step.rounded()) < 0.01 && step < 8
            }
            #expect(placed && abs(bar.width - width) < 0.01, "\(label): an activation at \(bar) isn't on a lifeline",
                    sourceLocation: sourceLocation)
        }
    }

    /// Points along a straight line, a point apart.
    static func sample(_ from: CGPoint, _ to: CGPoint) -> [CGPoint] {
        let length = max(abs(to.x - from.x), abs(to.y - from.y))
        let steps = max(1, Int(length))
        return (0...steps).map { step in
            let t = CGFloat(step) / CGFloat(steps)
            return CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
        }
    }
}
