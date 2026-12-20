import CoreGraphics
import KitMermaid
@testable import KitMermaidScene
import Testing

struct TimelineDiagramTests {
    @Test func readsSectionsPeriodsEventsAndContinuations() throws {
        let source = """
        ---
        title: Release history
        ---
        timeline
          %% a comment
          section Foundation
          2023 : Parser shipped : iPhone support
          : Accessibility labels
          section Empty
          section Current
          09:30 : Design review
          Later
        """
        guard case .timeline(let diagram) = try GraphDiagram.read(source).get() else {
            Issue.record("expected a timeline")
            return
        }
        #expect(diagram.title == "Release history")
        #expect(diagram.sections.map(\.name) == ["Foundation", "Empty", "Current"])
        #expect(diagram.periods.map(\.label) == ["2023", "09:30", "Later"])
        #expect(diagram.events.map(\.text) == ["Parser shipped", "iPhone support", "Accessibility labels", "Design review"])
        #expect(diagram.periods[0].events == [0, 1, 2])
        #expect(diagram.events.map(\.period) == [0, 0, 0, 1])
        #expect(diagram.periods.map(\.section) == [0, 2, 2])
    }

    @Test func recognizesOnlySpacedOrEdgeColonsAndExactDirectives() throws {
        let source = """
        timeline
        title\tClock
        section\tDay one
        09:30 : Open https://example.test:8443/a:b
        titlecase : remains a period
        sectioned : also a period
        Unicode :\u{301} scalar event
        """
        guard case .timeline(let diagram) = try GraphDiagram.read(source).get() else {
            Issue.record("expected a timeline")
            return
        }
        #expect(diagram.title == "Clock")
        #expect(diagram.periods.map(\.label) == ["09:30", "titlecase", "sectioned", "Unicode"])
        #expect(diagram.events.map(\.text) == ["Open https://example.test:8443/a:b", "remains a period", "also a period", "\u{301} scalar event"])
    }

    @Test func refusesInvalidGrammarWithExactReasons() {
        #expect(GraphDiagram.read("timeline extra\nNow") == .failure(NotDrawn(reason: "unexpected text after `timeline`")))
        #expect(GraphDiagram.read("timeline\ntitle\nNow") == .failure(NotDrawn(reason: "expected a Timeline title before sections and periods")))
        #expect(GraphDiagram.read("timeline\nNow\ntitle Late") == .failure(NotDrawn(reason: "expected a Timeline title before sections and periods")))
        #expect(GraphDiagram.read("timeline\ntitle One\ntitle Two\nNow") == .failure(NotDrawn(reason: "expected a Timeline title before sections and periods")))
        #expect(GraphDiagram.read("timeline\nsection\nNow") == .failure(NotDrawn(reason: "a Timeline section needs a name")))
        #expect(GraphDiagram.read("timeline\n: Event") == .failure(NotDrawn(reason: "a Timeline continuation needs a preceding period")))
        #expect(GraphDiagram.read("timeline\nNow :") == .failure(NotDrawn(reason: "a Timeline event needs text")))
        #expect(GraphDiagram.read("timeline\n%% only") == .failure(NotDrawn(reason: "a Timeline needs at least one period")))

        let periods = (0...24).map(String.init).joined(separator: "\n")
        #expect(GraphDiagram.read("timeline\n\(periods)") == .failure(NotDrawn(reason: "more than 24 Timeline periods")))
        let events = (0...48).map { "event \($0)" }.joined(separator: " : ")
        #expect(GraphDiagram.read("timeline\nNow : \(events)") == .failure(NotDrawn(reason: "more than 48 Timeline events")))
    }

    @Test func drawsCompactTimelineWithIndexedPeriodAndEventHits() throws {
        let source = """
        timeline
        title Product
        section First
        2024 : Started : Shipped
        section Empty
        section Next
        2025 : Grew
        """
        guard case .timeline(let diagram) = try GraphDiagram.read(source).get() else {
            Issue.record("expected a timeline")
            return
        }
        let graphic = try TimelineGraphic.make(diagram, fonts: .system(size: 13), compact: true,
                                               budget: LayoutBudget(.seconds(5)))
        #expect(graphic.size.width <= 300)
        #expect(graphic.hits.map(\.part) == [Part(.node, 0), Part(.note, 0), Part(.note, 1),
                                            Part(.node, 1), Part(.note, 2)])
        let groupText = graphic.elements.compactMap { element -> String? in
            guard case .text(let text, _, .group) = element else { return nil }
            return text
        }
        #expect(groupText == ["First", "Next"])
        #expect(graphic.elements.count { if case .note = $0 { true } else { false } } == 3)
    }

    @Test func describesPeriodsAndFlatEvents() throws {
        let source = """
        timeline
        title Releases
        section Stable
        2024 : General availability : Patch
        """
        #expect(try DiagramAnnotationText.describe(source, Part(.node, 0)) == [
            "Diagram: timeline", "Title: Releases", "Target: period 2024", "Section: Stable"
        ])
        #expect(try DiagramAnnotationText.describe(source, Part(.note, 1)) == [
            "Diagram: timeline", "Title: Releases", "Target: event Patch", "Period: 2024", "Section: Stable"
        ])
        #expect(throws: NotDrawn.self) { try DiagramAnnotationText.describe(source, Part(.note, 2)) }
    }
}
