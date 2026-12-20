import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

struct GanttDiagramTests {
    @Test func parsesSectionsDependenciesDurationsAndDeclarationParts() throws {
        let source = """
        ---
        title: Release plan
        ---
        gantt
        dateFormat YYYY-MM-DD
        section Build
        Compile : compile, 2026-01-02, 3d
        Ship : milestone, ship, after compile, 0d
        """
        guard case .gantt(let diagram) = try GraphDiagram.read(source).get() else {
            Issue.record("expected a Gantt chart")
            return
        }
        #expect(diagram.title == "Release plan")
        #expect(diagram.sections[0].declarationIndex == 0)
        #expect(diagram.tasks[0].declarationIndex == 1)
        #expect(diagram.tasks[1].declarationIndex == 2)
        #expect(diagram.tasks[0].end.label == "2026-01-05")
        #expect(diagram.tasks[1].start == diagram.tasks[0].end)
        #expect(try DiagramAnnotationText.summary(source, Part(.node, 1)) == "task Ship")
        #expect(throws: NotDrawn.self) { try DiagramAnnotationText.summary(source, Part(.heading, 0)) }
        #expect(try DiagramAnnotationText.describe(source, Part(.node, 1)) == [
            "Diagram: gantt",
            "Title: Release plan",
            "Target: task Ship",
            "Section: Build",
            "Start: 2026-01-05",
            "End: 2026-01-05",
            "Milestone: yes"
        ])

        guard case .gantt(let keywordPrefix) = try GraphDiagram.read(
            "gantt\ndateFormatMigration : 2026-01-01, 1d"
        ).get() else {
            Issue.record("expected a Gantt chart")
            return
        }
        #expect(keywordPrefix.tasks.map(\.label) == ["dateFormatMigration"])

        guard case .gantt(let tabsAndRepeatedSections) = try GraphDiagram.read(
            "gantt\ntitle\tTabbed\ndateFormat\tYYYY-MM-DD\nsection\tSame\nA : 2026-01-01, 1d\nsection\tSame\nB : 2026-01-02, 1d"
        ).get() else {
            Issue.record("expected a Gantt chart")
            return
        }
        #expect(tabsAndRepeatedSections.title == "Tabbed")
        #expect(tabsAndRepeatedSections.sections.map(\.name) == ["Same", "Same"])
        #expect(tabsAndRepeatedSections.sections.map(\.declarationIndex) == [0, 2])
        #expect(tabsAndRepeatedSections.tasks.map(\.section) == [0, 1])

        guard case .gantt(let parity) = try GraphDiagram.read(
            "gantt\nA : DONE, 2200-12-30, 0002d\nB : after\tDONE, 1d"
        ).get() else {
            Issue.record("expected a Gantt chart")
            return
        }
        #expect(parity.tasks[0].end.label == "2201-01-01")
        #expect(parity.tasks[1].start.label == "2201-01-01")
    }

    @Test func rejectsExactGrammarAndScheduleFailures() {
        let cases: [(String, String)] = [
            ("gantt extra\nA : 2026-01-01, 1d", "unexpected text after `gantt`"),
            ("gantt\ntitle\nA : 2026-01-01, 1d", "expected a title before sections and tasks"),
            ("gantt\nA : 2026-01-01, 1d\ntitle Late", "expected a title before sections and tasks"),
            ("gantt\ndateFormat DD-MM-YYYY\nA : 2026-01-01, 1d", "only `dateFormat YYYY-MM-DD` before sections and tasks is supported"),
            ("gantt\nsection", "a Gantt section needs a name"),
            ("gantt\nNo schedule", "a Gantt task needs a label and a schedule"),
            ("gantt\nA : 2026-01-01", "a Gantt task needs a start and an end"),
            ("gantt\nA : done, 2026-01-01, 1d", "invalid Gantt task ID"),
            ("gantt\nA : milestone, milestone, 2026-01-01, 0d", "invalid Gantt task ID"),
            ("gantt\nA : id, 2026-01-01, 1d\nB : id, 2026-01-02, 1d", "duplicate Gantt task ID"),
            ("gantt\nA : after missing, 1d", "invalid Gantt task start"),
            ("gantt\nA : 2026-02-30, 1d", "invalid Gantt task start"),
            ("gantt\nA : 2026-01-01, 0d", "invalid Gantt task end"),
            ("gantt\nA : 2026-01-01, 0w", "invalid Gantt task end"),
            ("gantt\nA : milestone, 2026-01-01, 00d", "invalid Gantt task end"),
            ("gantt\nA : 2026-01-01, 3661d", "invalid Gantt task end"),
            ("gantt\nA : 2201-01-01, 1d", "invalid Gantt task start"),
            ("gantt\nA : milestone, 2026-01-01, 1d", "a milestone must have zero duration"),
            ("gantt\nA : 2026-01-02, 2026-01-01", "a Gantt task must end after it starts"),
            ("gantt", "a Gantt chart needs at least one task"),
            ("gantt\nA : 2019-01-01, 2030-01-01", "the Gantt chart spans more than 3660 days")
        ]
        for (source, message) in cases {
            #expect(GraphDiagram.read(source) == .failure(NotDrawn(reason: message)), Comment(rawValue: source))
        }
    }

    @Test func enforcesTaskLimit() {
        let tasks = (0..<37).map { "T\($0) : 2026-01-01, 1d" }.joined(separator: "\n")
        #expect(GraphDiagram.read("gantt\n\(tasks)") == .failure(NotDrawn(reason: "more than 36 Gantt tasks")))
    }

    @Test func laysOutAxisBarsMilestoneAndWholeTaskTargets() throws {
        let source = """
        gantt
        section Empty
        section Work
        Build : build, 2026-01-01, 2w
        Release : milestone, after build, 0d
        """
        guard case .gantt(let diagram) = try GraphDiagram.read(source).get() else {
            Issue.record("expected a Gantt chart")
            return
        }
        let fonts = MermaidGraphic.Fonts.system(size: 13)
        let full = try GanttGraphic.make(diagram, fonts: fonts, compact: false, budget: LayoutBudget(.seconds(5)))
        let compact = try GanttGraphic.make(diagram, fonts: fonts, compact: true, budget: LayoutBudget(.seconds(5)))
        #expect(compact.size.width <= 300)
        let dateLabels = compact.elements.compactMap { element -> (String, CGPoint)? in
            guard case .text(let text, let point, .label) = element,
                  text.first?.isNumber == true else { return nil }
            return (text, point)
        }.sorted { $0.1.x < $1.1.x }
        for (left, right) in zip(dateLabels, dateLabels.dropFirst()) {
            let leftEdge = left.1.x + GraphicText.width(left.0, fonts.node) / 2
            let rightEdge = right.1.x - GraphicText.width(right.0, fonts.node) / 2
            #expect(leftEdge <= rightEdge)
        }
        #expect(full.elements.contains { if case .rule = $0 { true } else { false } })
        #expect(full.elements.contains { if case .band = $0 { true } else { false } })
        #expect(full.elements.contains { if case .node(.diamond, _) = $0 { true } else { false } })
        #expect(!full.elements.contains { if case .text("Empty", _, _) = $0 { true } else { false } })
        #expect(!full.hits.contains { $0.part.target == .heading })
        #expect(full.hits.filter { $0.part == Part(.node, 0) }.count == 2)
        let taskHits = full.hits.filter { $0.part == Part(.node, 1) }
        #expect(taskHits.count == 2)
        guard taskHits.count == 2,
              case .box(let labelBox) = taskHits[0].shape,
              case .box(let plotBox) = taskHits[1].shape else {
            Issue.record("expected separate label and plot hit boxes")
            return
        }
        #expect(labelBox.minX == LayeredGraphic.margin)
        #expect(labelBox.maxX < plotBox.minX)
    }
}
