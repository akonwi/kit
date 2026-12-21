import CoreGraphics
import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

/// Groups laid out by `LayeredGraphic`: frames around what they hold,
/// nested, with their titles, edges crossing them, and groups flowing their
/// own way. Every layout passes `GraphicChecks`, which checks frames too;
/// the tests here check what is particular to groups.
struct GroupGraphicTests {
    static let fonts = MermaidGraphic.Fonts.system(size: 13)

    @Test func stackedGroupsFollowExternalPaths() throws {
        let nodes = (0..<4).map {
            LayeredLayout.Node(along: 24, across: 70, cluster: $0 < 3 ? $0 : nil)
        }
        let clusters = (0..<3).map { _ in LayeredLayout.Cluster(parent: nil, padding: 8) }
        // B leads to A through a node outside the regions; C is independent.
        let edges = [LayeredLayout.Edge(from: 1, to: 3), LayeredLayout.Edge(from: 3, to: 0)]
        let placed = try LayeredLayout.place(nodes, edges, clusters: clusters, stacks: [[4, 5, 6]],
                                             budget: LayoutBudget(.seconds(5)))
        #expect(placed.frames[1].maxY < placed.frames[0].minY)
        #expect(placed.frames[0].maxY < placed.frames[2].minY)
        #expect(placed.routes.count == edges.count)
    }

    typealias Graph = LayeredGraphic.Graph

    static func node(_ index: Int, _ text: String, in group: Int? = nil) -> LayeredGraphic.Node {
        LayeredGraphic.Node(shape: .box(radius: 4), lines: [text], part: Part(.node, index), group: group)
    }

    static func edge(_ index: Int, _ from: Int, _ to: Int, _ text: String? = nil) -> LayeredGraphic.Edge {
        LayeredGraphic.Edge(from: from, to: to, lines: text.map { [$0] } ?? [], part: Part(.edge, index))
    }

    static func group(_ index: Int, _ title: String?, in parent: Int? = nil,
                      flowing direction: LayeredGraphic.Direction? = nil) -> LayeredGraphic.Group {
        LayeredGraphic.Group(lines: title.map { [$0] } ?? [], part: Part(.subgraph, index), parent: parent,
                             direction: direction)
    }

    /// Edges into, out of and through nested groups, one crossing two
    /// frames at once and one back up across a frame.
    static let crossing = Graph(
        nodes: [node(0, "Client"), node(1, "Accept", in: 0), node(2, "Validate", in: 0), node(3, "Write", in: 1),
                node(4, "Index", in: 1), node(5, "Done")],
        edges: [edge(0, 0, 1, "request"), edge(1, 1, 2), edge(2, 2, 3, "ok"), edge(3, 3, 4), edge(4, 4, 5),
                edge(5, 5, 0), edge(6, 4, 1, "retry"), edge(7, 0, 3)],
        groups: [group(0, "Server", flowing: .right), group(1, "Store", in: 0)],
        title: "", summary: "Groups")

    /// A group no edge crosses flows its own way, with a group inside it
    /// flowing another; edges end on their frames.
    static let ownDirection = Graph(
        nodes: [node(0, "Start"), node(1, "End"), node(2, "Read", in: 0), node(3, "Parse", in: 0),
                node(4, "Check", in: 0), node(5, "Note", in: 1), node(6, "Log", in: 1)],
        edges: [edge(0, 0, 7), edge(1, 7, 1, "done"), edge(2, 2, 3), edge(3, 3, 4), edge(4, 4, 8),
                edge(5, 5, 6)],
        groups: [group(0, "Pipeline", flowing: .right), group(1, "Inner", in: 0, flowing: .down)],
        title: "Own directions", summary: "Groups")

    /// Loops on a group and on a node in it, an empty group, and a group
    /// with no title.
    static let loops = Graph(
        nodes: [node(0, "Retry", in: 0), node(1, "Settle", in: 2)],
        edges: [edge(0, 0, 0, "again"), edge(1, 2, 2, "repeat"), edge(2, 0, 1), edge(3, 1, 3)],
        groups: [group(0, "Retry loop"), group(1, "Empty"), group(2, nil)],
        title: "", summary: "Groups")

    /// A group no edge crosses, flowing its own way, inside one edges
    /// cross both ways; edges cross it and end on it on the same side, and
    /// one ends on the inner group's frame.
    static let mixed = Graph(
        nodes: [node(0, "Order"), node(1, "Accept", in: 0), node(2, "Bundle", in: 0), node(3, "Ship"),
                node(4, "Cut", in: 1), node(5, "Fold", in: 1), node(6, "Seal", in: 1)],
        edges: [edge(0, 0, 1, "in"), edge(1, 1, 8), edge(2, 8, 2, "packed"), edge(3, 2, 3), edge(4, 0, 7, "watch"),
                edge(5, 4, 5), edge(6, 5, 6), edge(7, 3, 1, "rework")],
        groups: [group(0, "Workshop", flowing: .left), group(1, "Packing", in: 0, flowing: .right)],
        title: "", summary: "Groups")

    @Test(arguments: ["crossing", "own direction", "loops", "mixed"])
    func everyLayoutIsReadable(_ name: String) throws {
        let graph = switch name {
        case "crossing": Self.crossing
        case "own direction": Self.ownDirection
        case "mixed": Self.mixed
        default: Self.loops
        }
        try GraphicChecks.expectEveryLayoutReadable(graph, fonts: Self.fonts, name)
    }

    /// Where each node is drawn, by its part.
    static func centers(_ graph: Graph, _ graphic: MermaidGraphic) -> [CGPoint] {
        let boxes = GraphicChecks.nodeBoxes(graph, graphic)
        return graph.nodes.map { CGPoint(x: boxes[$0.part]!.midX, y: boxes[$0.part]!.midY) }
    }

    /// A group no edge crosses flows its own way; one an edge crosses
    /// flows as its parent does, whatever it asks.
    @Test func groupsFlowTheirOwnWayUnlessCrossed() throws {
        let own = try LayeredGraphic.make(Self.ownDirection, fonts: Self.fonts, direction: .down,
                                          budget: LayoutBudget(.seconds(5)))
        let at = Self.centers(Self.ownDirection, own)
        // Read, Parse and Check run left to right in a row; Note above Log.
        #expect(at[2].y == at[3].y && at[3].y == at[4].y)
        #expect(at[2].x < at[3].x && at[3].x < at[4].x)
        #expect(at[5].x == at[6].x && at[5].y < at[6].y)

        let crossed = try LayeredGraphic.make(Self.crossing, fonts: Self.fonts, direction: .down,
                                              budget: LayoutBudget(.seconds(5)))
        let points = Self.centers(Self.crossing, crossed)
        // Server asks to flow right, but edges cross it: Accept is above
        // Validate, flowing down.
        #expect(points[1].y < points[2].y)

        // Inside Workshop, which edges cross, Packing still flows right:
        // Cut, Fold and Seal in a row, left to right.
        let mixed = try LayeredGraphic.make(Self.mixed, fonts: Self.fonts, direction: .down,
                                            budget: LayoutBudget(.seconds(5)))
        let row = Self.centers(Self.mixed, mixed)
        #expect(row[4].y == row[5].y && row[5].y == row[6].y)
        #expect(row[4].x < row[5].x && row[5].x < row[6].x)
        #expect(row[1].y < row[2].y)
    }

    /// Each frame is drawn behind what it holds, outer frames first, and
    /// each group's title in its frame.
    @Test func framesAreDrawnBehindWithTheirTitles() throws {
        let graphic = try LayeredGraphic.make(Self.crossing, fonts: Self.fonts, direction: .down,
                                              budget: LayoutBudget(.seconds(5)))
        let frames = graphic.elements.enumerated().compactMap { index, element -> (Int, CGRect)? in
            if case .frame(let rect) = element { return (index, rect) }
            return nil
        }
        #expect(frames.count == 2)
        #expect(frames.map(\.0) == [0, 1])
        #expect(frames[0].1.contains(frames[1].1))
        #expect(GraphicChecks.words(graphic, .group) == ["Server", "Store"])
        #expect(Set(graphic.parts) == Set((0..<6).map { Part(.node, $0) } + (0..<8).map { Part(.edge, $0) }
            + [Part(.subgraph, 0), Part(.subgraph, 1)]))
    }

    /// An edge between a group and what it holds isn't drawn.
    @Test func anEdgeIntoItsOwnGroupIsNotDrawn() {
        let graph = Graph(nodes: [Self.node(0, "Inside", in: 0)], edges: [Self.edge(0, 1, 0)],
                          groups: [Self.group(0, "Outer")], title: "", summary: "Groups")
        #expect(throws: NotDrawn(reason: "an edge joins a group to what it holds")) {
            try LayeredGraphic.make(graph, fonts: Self.fonts, direction: .down, budget: LayoutBudget(.seconds(5)))
        }
    }

    /// Each group's title sits at its frame's top left, inside its padding,
    /// whichever way the diagram and the group flow.
    @Test(arguments: ["crossing", "own direction", "loops", "mixed"])
    func titlesSitAtTheTopLeft(_ name: String) throws {
        let graph = switch name {
        case "crossing": Self.crossing
        case "own direction": Self.ownDirection
        case "mixed": Self.mixed
        default: Self.loops
        }
        let inset = LayeredGraphic.framePadding
        for direction in [LayeredGraphic.Direction.down, .up, .right, .left] {
            for compact in direction.sideways ? [false] : [false, true] {
                let graphic = try LayeredGraphic.make(graph, fonts: Self.fonts, direction: direction, compact: compact,
                                                      budget: LayoutBudget(.seconds(5)))
                let frames = GraphicChecks.frames(graph, graphic)
                let titles = GraphicChecks.titles(graph, graphic)
                #expect(titles.count == graph.groups.filter { !$0.lines.isEmpty }.count)
                for title in titles {
                    let frame = try #require(frames[graph.groups.firstIndex { $0.part == title.part }!])
                    #expect(abs(title.rect.minX - (frame.minX + inset)) < 0.5,
                            "\(name) \(direction)\(compact ? " compact" : ""): \(title.part) at \(title.rect) in \(frame)")
                    #expect(abs(title.rect.minY - (frame.minY + inset)) < 0.5,
                            "\(name) \(direction)\(compact ? " compact" : ""): \(title.part) at \(title.rect) in \(frame)")
                }
            }
        }
    }

    /// An edge ending on the frame of a group edges cross ends on the side
    /// it comes to, clear of the frame's corners, and the frame is no wider
    /// across the flow than what it holds, past its padding.
    @Test(arguments: [LayeredGraphic.Direction.down, .up, .right, .left])
    func anEdgeEndsOnAFrameClearOfItsCorners(_ direction: LayeredGraphic.Direction) throws {
        let graphic = try LayeredGraphic.make(Self.mixed, fonts: Self.fonts, direction: direction,
                                              budget: LayoutBudget(.seconds(5)))
        let workshop = try #require(GraphicChecks.frames(Self.mixed, graphic)[0])
        let watch = try #require(GraphicChecks.edges(graphic).first { $0.part == Part(.edge, 4) })
        let end = watch.head.tip
        let clear = LayeredGraphic.frameRadius + 4
        if direction.sideways {
            #expect(min(abs(end.x - workshop.minX), abs(end.x - workshop.maxX)) < 0.5, "\(direction): \(end)")
            #expect(end.y >= workshop.minY + clear && end.y <= workshop.maxY - clear, "\(direction): \(end) in \(workshop)")
        } else {
            #expect(min(abs(end.y - workshop.minY), abs(end.y - workshop.maxY)) < 0.5, "\(direction): \(end)")
            #expect(end.x >= workshop.minX + clear && end.x <= workshop.maxX - clear, "\(direction): \(end) in \(workshop)")
        }

        // What Workshop holds: its nodes, Packing, its title, the edges
        // and texts inside it, and where edges meet it.
        let boxes = GraphicChecks.nodeBoxes(Self.mixed, graphic)
        let packing = try #require(GraphicChecks.frames(Self.mixed, graphic)[1])
        var held = ([1, 2].map { boxes[Self.mixed.nodes[$0].part]! } + [packing])
            .reduce(CGRect.null) { $0.union($1) }
        let inside = workshop.insetBy(dx: -0.5, dy: -0.5)
        for edge in GraphicChecks.edges(graphic) {
            for point in edge.points() + [edge.head.tip] where inside.contains(point) {
                held = held.union(CGRect(origin: point, size: .zero))
            }
        }
        for plate in GraphicChecks.plates(graphic) where workshop.contains(plate) { held = held.union(plate) }
        let past = direction.sideways ? workshop.maxY - held.maxY : workshop.maxX - held.maxX
        // A line may pass a waypoint it skips by up to half the space
        // between placeholders.
        let slack = LayeredLayout.Style.standard.placeholderGap / 2 + 1
        #expect(past <= LayeredGraphic.framePadding + slack, "\(direction): \(held) in \(workshop)")
    }

    /// Where the lines of two edges cross, other than where they meet at
    /// a node they share.
    static func crossings(_ a: [CGPoint], _ b: [CGPoint]) -> [CGPoint] {
        func turn(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> CGFloat {
            (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
        }
        var found: [CGPoint] = []
        for (p, q) in zip(a, a.dropFirst()) {
            for (r, s) in zip(b, b.dropFirst())
            where turn(p, q, r) * turn(p, q, s) < 0 && turn(r, s, p) * turn(r, s, q) < 0 {
                found.append(r)
            }
        }
        return found
    }

    /// Laid out together, edges into and out of nested groups don't cross
    /// where an order of them that doesn't exists.
    @Test(arguments: [LayeredGraphic.Direction.down, .up, .right, .left])
    func edgesThroughNestedGroupsDontCross(_ direction: LayeredGraphic.Direction) throws {
        let graphic = try LayeredGraphic.make(Self.crossing, fonts: Self.fonts, direction: direction,
                                              budget: LayoutBudget(.seconds(5)))
        let lines = GraphicChecks.edges(graphic)
        for (i, a) in lines.enumerated() {
            for b in lines[(i + 1)...] {
                let found = Self.crossings(a.points(), b.points())
                #expect(found.isEmpty, "\(direction): \(a.part) and \(b.part) cross near \(found)")
            }
        }
    }

    /// Two edges from one node to one group, one crossing its frame and
    /// one ending on it, don't cross on the way.
    @Test(arguments: [LayeredGraphic.Direction.down, .up, .right, .left])
    func edgesToOneFrameDontCross(_ direction: LayeredGraphic.Direction) throws {
        let graphic = try LayeredGraphic.make(Self.mixed, fonts: Self.fonts, direction: direction,
                                              budget: LayoutBudget(.seconds(5)))
        let edges = GraphicChecks.edges(graphic)
        let into = try #require(edges.first { $0.part == Part(.edge, 0) }).points()
        let watch = try #require(edges.first { $0.part == Part(.edge, 4) }).points()
        let crossed = Self.crossings(into, watch)
        #expect(crossed.isEmpty, "\(direction): in and watch cross near \(crossed)")
    }
}
