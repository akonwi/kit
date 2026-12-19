import AppKit
import KitMermaid
import KitMermaidScene
import KitTranscript
import Testing
@testable import Kit

/// Opening a transcript's Mermaid diagram in a tab, and drawing it there.
@MainActor
struct DiagramPaneTests {
    private let flow = "flowchart LR\nA --> B\n"

    private func tabs(_ workspace: WorkspaceState) -> TileArrangement.Node { workspace.arrangement.root }

    @Test func opensInANewTileRightOfTheTranscript() throws {
        let workspace = WorkspaceState()
        workspace.openDiagram(flow, beside: .conversation)
        let pane = workspace.selected
        guard case .diagram = pane else { Issue.record("expected a diagram tab, got \(pane)"); return }
        #expect(pane.title == "Diagram")
        #expect(workspace.diagram(pane) == flow)
        #expect(tabs(workspace) == .split(.init(axis: .horizontal, ratio: 0.5,
            first: .tile(.init(panes: ["conversation"], selected: "conversation")),
            second: .tile(.init(panes: [pane.id], selected: pane.id)))))
    }

    @Test func reselectsTheTabShowingTheSameDiagram() {
        let workspace = WorkspaceState()
        workspace.openDiagram(flow, beside: .conversation)
        let first = workspace.selected
        workspace.openDiagram("flowchart TD\nC --> D\n", beside: .conversation)
        let second = workspace.selected
        #expect(second != first)

        workspace.openDiagram(flow, beside: .conversation)
        #expect(workspace.selected == first)
        #expect(workspace.panes == [.conversation, first, second])
    }

    @Test func aClosedOrRestoredDiagramTabIsGone() {
        let workspace = WorkspaceState()
        workspace.openDiagram(flow, beside: .conversation)
        let pane = workspace.selected
        workspace.close(pane)
        #expect(workspace.panes == [.conversation])
        #expect(workspace.diagram(pane) == nil)
        workspace.open(pane)
        #expect(workspace.panes == [.conversation])

        workspace.openDiagram(flow, beside: .conversation)
        let reopened = workspace.selected
        #expect(WorkspacePane(id: reopened.id) == nil)
        workspace.restore(workspace.arrangement)
        #expect(workspace.panes == [.conversation])
        #expect(workspace.diagram(reopened) == nil)
    }

    @Test func drawsSharpAtEachZoomWithinTheImageLimits() throws {
        let diagram = MermaidDiagram(source: flow)
        let picture = DiagramPicture(diagram: diagram, drawing: try diagram.drawing.get(),
                                     theme: MicaTheme(dark: true), displayScale: 2)
        #expect(picture.description == "flowchart · \(Int(picture.size.width.rounded())) × \(Int(picture.size.height.rounded()))")
        #expect(picture.renderScale(zoom: 0.5) == 2)
        #expect(picture.renderScale(zoom: 1) == 2)
        #expect(picture.renderScale(zoom: 1.25) == 3)
        #expect(picture.renderScale(zoom: 3) == 6)
        // A small diagram reaches 16× on a Retina screen.
        #expect(picture.size.width * 32 <= DiagramPicture.maximumSide)
        #expect(picture.size.width * picture.size.height * 32 * 32 <= DiagramPicture.maximumPixels)
        #expect(picture.renderScale(zoom: 16) == 32)

        let chain = "flowchart LR\n" + (0..<40).map { "N\($0) --> N\($0 + 1)" }.joined(separator: "\n")
        let wide = MermaidDiagram(source: chain)
        let long = DiagramPicture(diagram: wide, drawing: try wide.drawing.get(), theme: MicaTheme(dark: true), displayScale: 2)
        #expect(long.renderScale(zoom: 16) == (DiagramPicture.maximumSide / long.size.width).rounded(.down))

        let image = try #require(picture.image(scale: picture.renderScale(zoom: 1)))
        #expect(image.width == Int((picture.size.width * 2).rounded()))
        #expect(image.height == Int((picture.size.height * 2).rounded()))
        let plate = try #require(picture.image(scale: picture.exportScale, plate: true))
        #expect(plate.width == Int(((picture.size.width + 32) * 2).rounded()))
        #expect(plate.height == Int(((picture.size.height + 32) * 2).rounded()))
    }

    /// A diagram too long to copy at twice its size is copied at the
    /// largest scale the image limits allow, between 1x and 2x.
    @Test func copiesAnOversizedDiagramWithinTheImageLimits() throws {
        // The shortest exchange whose copy at 2x would be longer than the
        // limit; it still fits the limit at 1x.
        var found: DiagramPicture?
        for count in stride(from: 40, through: 196, by: 4) {
            let source = "sequenceDiagram\n  participant A\n  participant B\n"
                + (0..<count).map { "  A->>B: message \($0)" }.joined(separator: "\n")
            let diagram = MermaidDiagram(source: source)
            let picture = DiagramPicture(diagram: diagram, drawing: try diagram.drawing.get(),
                                         theme: MicaTheme(dark: false), displayScale: 2)
            if max(picture.plateSize.width, picture.plateSize.height) * 2 > DiagramPicture.maximumSide {
                found = picture
                break
            }
        }
        let picture = try #require(found)
        let plate = picture.plateSize
        try #require(max(plate.width, plate.height) <= DiagramPicture.maximumSide)
        let limit = min(DiagramPicture.maximumSide / max(plate.width, plate.height),
                        (DiagramPicture.maximumPixels / (plate.width * plate.height)).squareRoot())
        #expect(picture.exportScale == limit)
        #expect(picture.exportScale >= 1 && picture.exportScale < 2)

        let image = try #require(picture.image(scale: picture.exportScale, plate: true))
        #expect(CGFloat(max(image.width, image.height)) <= DiagramPicture.maximumSide)
        #expect(CGFloat(image.width * image.height) <= DiagramPicture.maximumPixels)
        #expect(abs(CGFloat(image.height) - plate.height * picture.exportScale) <= 1)
    }

    /// A state diagram opens in the pane as its graphic (ADR 0092): named
    /// for its kind, pointed at by part, drawn sharp, and copied at 2x on a
    /// plate.
    @Test func drawsAStateDiagramAsItsGraphic() throws {
        let source = "stateDiagram-v2\n  [*] --> Idle\n  Idle --> Busy : start\n  Busy --> Idle : done\n  Busy --> [*]\n"
        let diagram = MermaidDiagram(source: source)
        let content = try DiagramContent.of(diagram).get()
        guard case .graphic(let graphic, _) = content else {
            Issue.record("expected a graphic, got \(content)")
            return
        }
        let picture = DiagramPicture(diagram: diagram, content: content, theme: MicaTheme(dark: true), displayScale: 2)
        #expect(picture.size == graphic.size)
        #expect(picture.description
            == "state diagram · \(Int(graphic.size.width.rounded())) × \(Int(graphic.size.height.rounded()))")
        guard case .graphic(let parts) = picture.parts else {
            Issue.record("expected the graphic's parts")
            return
        }
        #expect(parts == graphic)
        for case .node(.box, let rect) in graphic.elements {
            #expect(picture.parts.part(at: CGPoint(x: rect.midX, y: rect.midY))?.target == .state)
        }
        #expect(picture.renderScale(zoom: 1) == 2)

        let image = try #require(picture.image(scale: picture.renderScale(zoom: 1)))
        #expect(image.width == Int((graphic.size.width * 2).rounded()))
        #expect(image.height == Int((graphic.size.height * 2).rounded()))
        #expect(picture.exportScale == 2)
        let plate = try #require(picture.image(scale: picture.exportScale, plate: true))
        #expect(plate.width == Int(((graphic.size.width + 32) * 2).rounded()))
        #expect(plate.height == Int(((graphic.size.height + 32) * 2).rounded()))
    }

    /// A sequence diagram opens as its graphic too, named a sequence
    /// diagram and pointed at by its participants' boxes (ADR 0092).
    @Test func drawsASequenceDiagramAsItsGraphic() throws {
        let source = "sequenceDiagram\n  actor U as User\n  participant K as Kit\n  U->>K: ask\n  K-->>U: answer\n"
        let diagram = MermaidDiagram(source: source)
        let content = try DiagramContent.of(diagram).get()
        guard case .graphic(let graphic, _) = content else {
            Issue.record("expected a graphic, got \(content)")
            return
        }
        let picture = DiagramPicture(diagram: diagram, content: content, theme: MicaTheme(dark: false), displayScale: 2)
        #expect(picture.description
            == "sequence diagram · \(Int(graphic.size.width.rounded())) × \(Int(graphic.size.height.rounded()))")
        var shapes: [Part] = []
        for case .node(_, let rect) in graphic.elements {
            if let part = picture.parts.part(at: CGPoint(x: rect.midX, y: rect.midY)) { shapes.append(part) }
        }
        #expect(shapes == [Part(.participant, 0), Part(.participant, 0), Part(.participant, 1), Part(.participant, 1)])
        let image = try #require(picture.image(scale: picture.renderScale(zoom: 1)))
        #expect(image.width == Int((graphic.size.width * 2).rounded()))
    }

    /// A flowchart opens as its graphic too, named a flowchart and pointed
    /// at by its nodes, and by its subgraphs' titles when it has them
    /// (ADR 0092).
    @Test func drawsAFlowchartAsItsGraphic() throws {
        let source = "flowchart TD\n  A[Start] --> B{Valid?}\n  B -->|yes| C([Save])\n  B -.->|no| A\n"
        let diagram = MermaidDiagram(source: source)
        let content = try DiagramContent.of(diagram).get()
        guard case .graphic(let graphic, _) = content else {
            Issue.record("expected a graphic, got \(content)")
            return
        }
        let picture = DiagramPicture(diagram: diagram, content: content, theme: MicaTheme(dark: false), displayScale: 2)
        #expect(picture.size == graphic.size)
        #expect(picture.description
            == "flowchart · \(Int(graphic.size.width.rounded())) × \(Int(graphic.size.height.rounded()))")
        var nodes: [Part] = []
        for case .node(_, let rect) in graphic.elements {
            if let part = picture.parts.part(at: CGPoint(x: rect.midX, y: rect.midY)) { nodes.append(part) }
        }
        #expect(nodes == [Part(.node, 0), Part(.node, 1), Part(.node, 2)])
        #expect(picture.renderScale(zoom: 1) == 2)
        let image = try #require(picture.image(scale: picture.renderScale(zoom: 1)))
        #expect(image.width == Int((graphic.size.width * 2).rounded()))
        #expect(image.height == Int((graphic.size.height * 2).rounded()))

        let grouped = MermaidDiagram(source: "flowchart TD\n  subgraph one[Inside]\n    A --> B\n  end\n  B --> C\n")
        let framed = try DiagramContent.of(grouped).get()
        guard case .graphic(let groupedGraphic, _) = framed else {
            Issue.record("expected a graphic, got \(framed)")
            return
        }
        let groupedPicture = DiagramPicture(diagram: grouped, content: framed, theme: MicaTheme(dark: false),
                                            displayScale: 2)
        #expect(groupedPicture.description.hasPrefix("flowchart · "))
        var titles: [Part] = []
        for case .text(_, let point, .group) in groupedGraphic.elements {
            if let part = groupedPicture.parts.part(at: point) { titles.append(part) }
        }
        #expect(titles == [Part(.subgraph, 0)])
    }
}
