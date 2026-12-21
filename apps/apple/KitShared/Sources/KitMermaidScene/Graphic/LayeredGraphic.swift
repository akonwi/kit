import CoreGraphics
import CoreText
import Foundation
import KitMermaid

/// A graph-shaped diagram laid out with the layered layout as a graphic
/// (ADR 0092): nodes in their shapes, curved edges in their strokes with
/// their own ending each, edge text on plates, wrapped rather than cut,
/// loops beside their node, groups framed with their title, and a title
/// above. Each diagram type that is a graph describes itself as a `Graph`
/// and is drawn by it.
enum LayeredGraphic {
    /// The way edges flow.
    enum Direction: Equatable {
        case down, up, right, left

        var sideways: Bool { self == .right || self == .left }
        var vertical: Self { self == .left ? .up : self == .right ? .down : self }
    }

    enum GroupFit: String { case source, vertical, stacked }

    struct Node {
        var shape: MermaidGraphic.NodeShape
        /// The text drawn in it, a line each, wrapped to fit; none for a dot
        /// or a ring.
        var lines: [String]
        var part: Part
        /// The innermost group it is in, if any.
        var group: Int?
        /// Class attributes and methods, in separate compartments below the heading.
        var sections: [[String]] = []
    }

    struct Edge {
        /// What it leaves and enters: the index of a node, or of a group
        /// past the nodes (the node count plus the group's index), whose
        /// frame it then ends on.
        var from: Int
        var to: Int
        /// Its text, a line each, wrapped to fit, or none.
        var lines: [String]
        var part: Part
        var stroke = MermaidGraphic.Stroke.solid
        var ending = MermaidGraphic.Ending.arrow
        /// Whether the branch is an independent annotation target.
        var annotatable = true
        var beginning = MermaidGraphic.Ending.none
        var fromCount = ""
        var toCount = ""
    }

    /// Nodes and groups framed together under a title. A group no edge
    /// crosses is laid out on its own, flowing its own direction, and
    /// placed as one node; one an edge crosses, to or from something inside
    /// it, is laid out with what holds it, flowing as that does, as Mermaid
    /// lays it out.
    struct Group {
        /// Its title, a line each, wrapped to fit; none for no title.
        var lines: [String]
        var part: Part
        /// The group it is in, which comes before it, if any.
        var parent: Int?
        /// The way its edges flow, or nil to flow as its parent does.
        var direction: Direction?
        /// Whether it is one of a state's concurrent regions: framed dashed,
        /// with no title, and not pointed at itself; its part is its
        /// parent's.
        var region = false
    }

    /// A note beside a node, across the flow from it: before it (left, or
    /// above flowing sideways) or after it, joined to it by a dotted line.
    struct Note {
        /// The index of the node it's beside.
        var node: Int
        var before: Bool
        /// Its text, a line each, wrapped to fit.
        var lines: [String]
        var part: Part
    }

    struct Graph {
        var nodes: [Node]
        var edges: [Edge]
        var groups: [Group] = []
        /// Notes beside nodes, at most one on each side of a node.
        var notes: [Note] = []
        var title: String
        /// What the diagram is, for VoiceOver.
        var summary: String
        /// Why a diagram with an edge between a group and something it
        /// holds isn't drawn, in the diagram's own words.
        var inward = "an edge joins a group to what it holds"
    }

    /// The widest a node's or an edge's text runs before it wraps, and in a
    /// compact graphic.
    static let nodeTextLimit: CGFloat = 180
    static let labelTextLimit: CGFloat = 200
    static let compactTextLimit: CGFloat = 150
    /// The widest a circle's or a diamond's text runs before it wraps,
    /// since they grow both ways with it.
    static let roundTextLimit: CGFloat = 120
    /// Space around a diamond's text, inside the box the diamond is drawn
    /// around; a diamond is twice that box's width, and at least a third
    /// as tall as it is wide.
    static let diamondPadding = CGSize(width: 10, height: 4)
    static let diamondAspect: CGFloat = 0.3
    /// The depth of a cylinder's elliptical top and bottom.
    static let cylinderDepth: CGFloat = 5
    /// The smallest circle.
    static let minimumDiameter: CGFloat = 44
    /// Space around a node's text, and in a compact graphic, and a box's
    /// narrowest width.
    static let padding = CGSize(width: 16, height: 9)
    static let compactPadding = CGSize(width: 10, height: 9)
    static let minimumWidth: CGFloat = 64
    static let sectionPadding: CGFloat = 5
    /// The radius of a dot and of a ring.
    static let dotRadius: CGFloat = 7
    static let ringRadius: CGFloat = 9
    /// A diamond with no text, as a state diagram's choice.
    static let choiceSize: CGFloat = 26
    /// A bar's length across the flow and its thickness along it.
    static let barLength: CGFloat = 72
    static let barThickness: CGFloat = 7
    /// Space around an edge's text on its plate.
    static let platePadding = CGSize(width: 6, height: 3)
    /// How far a loop on a node reaches past it.
    static let loopReach: CGFloat = 26
    /// Space between the texts of loops on one node, stacked beside it.
    static let loopPlateGap: CGFloat = 4
    /// The room a loop with no text keeps among several on one node.
    static let loopBand: CGFloat = 12
    /// Space around a note's text, and the length of the line joining it to
    /// its node.
    static let notePadding = CGSize(width: 8, height: 5)
    static let noteLine: CGFloat = 16
    /// Space between a group's frame and what it holds, and between its
    /// title and what it holds below the title.
    static let framePadding: CGFloat = 12
    static let frameTitleGap: CGFloat = 6
    /// The radius of a frame's corners.
    static let frameRadius: CGFloat = 6
    /// Space around the drawing, and between the title and the drawing.
    static let margin: CGFloat = 6
    static let titleGap: CGFloat = 12
    /// The largest drawing, by side and by area, in points: small enough
    /// that both apps can draw it whole as an image at 1x, margins included,
    /// within their 8,192-pixel side and 16-million-pixel limits.
    static let maxSide: CGFloat = 8_000
    static let maxArea: CGFloat = 15_000_000

    /// What is laid out together drawn: the whole diagram, or a group no
    /// edge crosses, in its own points from its top left. A group's is its
    /// frame and what it holds.
    private struct Drawing {
        var size: CGSize
        var frames: [MermaidGraphic.Element] = []
        var lines: [MermaidGraphic.Element] = []
        var plates: [MermaidGraphic.Element] = []
        var shapes: [MermaidGraphic.Element] = []
        var hits: [MermaidGraphic.Hit] = []

        mutating func add(_ child: Drawing, at origin: CGPoint) {
            let offset = CGVector(dx: origin.x, dy: origin.y)
            frames += child.frames.map { $0.moved(by: offset) }
            lines += child.lines.map { $0.moved(by: offset) }
            plates += child.plates.map { $0.moved(by: offset) }
            shapes += child.shapes.map { $0.moved(by: offset) }
            hits += child.hits.map { $0.moved(by: offset) }
        }
    }

    /// Keep each multiplicity beside its own endpoint, never on a stroke,
    /// another caption, or inside a class box.
    private static func addMultiplicities(to drawing: inout Drawing, graph: Graph, font: CTFont,
                                          budget: LayoutBudget) throws {
        let edges = drawing.lines.compactMap { element -> MermaidGraphic.Edge? in
            guard case .edge(let edge) = element else { return nil }
            return edge
        }
        let captions = edges.filter {
            $0.part.target == .edge && graph.edges.indices.contains($0.part.index) &&
                (!graph.edges[$0.part.index].fromCount.isEmpty || !graph.edges[$0.part.index].toCount.isEmpty)
        }
        guard !captions.isEmpty else { return }
        let lineHeight = GraphicText.lineHeight(font)
        var occupied = (drawing.frames + drawing.plates + drawing.shapes).map(\.extent).filter { !$0.isNull }
        let strokes = edges.flatMap { edge in
            let points = edge.points()
            return zip(points, points.dropFirst()).map { a, b in
                CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
                    .insetBy(dx: -1, dy: -1)
            }
        }
        for edge in captions {
            try budget.check()
            let relation = graph.edges[edge.part.index]
            for (text, end, marker) in [(relation.fromCount, edge.tail, edge.beginning),
                                        (relation.toCount, edge.head, edge.ending)] where !text.isEmpty {
                let lines = GraphicText.wrap([text], font, limit: compactTextLimit)
                guard !lines.isEmpty else { continue }
                let width = (lines.map(\.width).max() ?? 0) + 4
                let height = CGFloat(lines.count) * lineHeight + 2
                let normal = CGVector(dx: -end.direction.dy, dy: end.direction.dx)
                let across = abs(normal.dx) * width / 2 + abs(normal.dy) * height / 2
                let along = abs(end.direction.dx) * width / 2 + abs(end.direction.dy) * height / 2
                let clearance = marker == .none ? 0 : MermaidGraphic.relationMarkerWidth / 2
                var chosen: CGRect?
                for distance in [CGFloat(3), 9, 15, 22] where chosen == nil {
                    for side in [CGFloat(1), -1] where chosen == nil {
                        let x = end.tip.x - end.direction.dx * (along + distance) + normal.dx * (across + clearance + 2) * side
                        let y = end.tip.y - end.direction.dy * (along + distance) + normal.dy * (across + clearance + 2) * side
                        let rect = CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
                        if !occupied.contains(where: { $0.intersects(rect) }) && !strokes.contains(where: { $0.intersects(rect) }) {
                            chosen = rect
                        }
                    }
                }
                guard let rect = chosen else { throw NotDrawn(reason: "the relationship multiplicities don't fit") }
                occupied.append(rect)
                drawing.plates.append(.plate(rect))
                for (index, line) in lines.enumerated() {
                    drawing.plates.append(.text(line.text, at: CGPoint(x: rect.midX,
                        y: rect.minY + 1 + (CGFloat(index) + 0.5) * lineHeight), .label))
                }
                drawing.hits.append(MermaidGraphic.Hit(part: edge.part, shape: .box(rect)))
            }
        }
    }

    /// The graph drawn flowing direction. A compact graphic is for a narrow
    /// column: text the same size, wrapped sooner, with edge texts between
    /// the same layers staggered along the flow rather than set side by
    /// side, and closer spacing.
    static func make(_ graph: Graph, fonts: MermaidGraphic.Fonts, direction: Direction,
                     compact: Bool = false, groupFit: GroupFit = .source, budget: LayoutBudget) throws -> MermaidGraphic {
        let padding = compact ? Self.compactPadding : Self.padding
        let framePadding = groupFit == .stacked ? 8 : Self.framePadding
        let nodeTextLimit = compact ? Self.compactTextLimit : Self.nodeTextLimit
        let labelTextLimit = compact ? Self.compactTextLimit : Self.labelTextLimit
        let nodeLine = GraphicText.lineHeight(fonts.node)
        let labelLine = GraphicText.lineHeight(fonts.label)
        let nodeCount = graph.nodes.count
        let groups = graph.groups

        // Each node's text and size on the drawing.
        var texts: [[GraphicText.Line]] = []
        var sizes: [CGSize] = []
        var sections: [[[GraphicText.Line]]] = []
        for node in graph.nodes {
            let round = switch node.shape {
            case .circle, .diamond: true
            default: false
            }
            let lines = GraphicText.wrap(node.lines, fonts.node, limit: round ? min(nodeTextLimit, roundTextLimit)
                                                                                : nodeTextLimit)
            let compartments = node.sections.map { GraphicText.wrap($0, fonts.node, limit: nodeTextLimit) }
            let widest = (lines + compartments.flatMap { $0 }).map(\.width).max() ?? 0
            let tall = CGFloat(max(lines.count, 1)) * nodeLine
                + compartments.reduce(0) { $0 + CGFloat($1.count) * nodeLine + 2 * sectionPadding }
            texts.append(lines)
            sections.append(compartments)
            switch node.shape {
            case .dot:
                texts[texts.count - 1] = []
                sizes.append(CGSize(width: dotRadius * 2, height: dotRadius * 2))
            case .ring:
                texts[texts.count - 1] = []
                sizes.append(CGSize(width: ringRadius * 2, height: ringRadius * 2))
            case .bar:
                // Turned to lie across the flow where it is laid out.
                texts[texts.count - 1] = []
                sizes.append(CGSize(width: barLength, height: barThickness))
            case .diamond where lines.isEmpty:
                sizes.append(CGSize(width: choiceSize, height: choiceSize))
            // A sequence diagram's actor isn't laid out in a graph.
            case .box, .actor:
                sizes.append(CGSize(width: max(minimumWidth, (widest + padding.width * 2).rounded(.up)),
                                    height: (tall + padding.height * 2).rounded(.up)))
            case .stadium:
                let height = (tall + padding.height * 2).rounded(.up)
                sizes.append(CGSize(width: max(minimumWidth, (widest + padding.width * 2 + height / 2).rounded(.up)),
                                    height: height))
            case .circle:
                let diameter = max(minimumDiameter, ((widest * widest + tall * tall).squareRoot()
                                                     + padding.height * 2).rounded(.up))
                sizes.append(CGSize(width: diameter, height: diameter))
            case .cylinder(let depth):
                sizes.append(CGSize(width: max(minimumWidth, (widest + padding.width * 2).rounded(.up)),
                                    height: (tall + padding.height * 2 + depth * 3).rounded(.up)))
            case .diamond:
                // The text's box, padded, fits a rhombus twice its size.
                let inner = CGSize(width: widest + diamondPadding.width * 2, height: tall + diamondPadding.height * 2)
                sizes.append(CGSize(width: (inner.width * 2).rounded(.up),
                                    height: (max(inner.height, inner.width * diamondAspect) * 2).rounded(.up)))
            }
        }
        try budget.check()

        // Each edge's text and its plate's size on the drawing.
        var labels: [[GraphicText.Line]] = []
        var plates: [CGSize?] = []
        for edge in graph.edges {
            let lines = GraphicText.wrap(edge.lines, fonts.label, limit: labelTextLimit)
            labels.append(lines)
            plates.append(lines.isEmpty ? nil : CGSize(
                width: ((lines.map(\.width).max() ?? 0) + platePadding.width * 2).rounded(.up),
                height: (CGFloat(lines.count) * labelLine + platePadding.height * 2).rounded(.up)))
        }

        // Each note's text and size on the drawing, and the notes on each
        // node.
        var noteTexts: [[GraphicText.Line]] = []
        var noteSizes: [CGSize] = []
        var notesOn: [Int: [Int]] = [:]
        for (index, note) in graph.notes.enumerated() {
            guard (0..<nodeCount).contains(note.node) else { throw NotDrawn(reason: "a note is beside nothing drawn") }
            let lines = GraphicText.wrap(note.lines, fonts.label, limit: labelTextLimit)
            noteTexts.append(lines)
            noteSizes.append(CGSize(width: ((lines.map(\.width).max() ?? 0) + notePadding.width * 2).rounded(.up),
                                    height: (CGFloat(max(lines.count, 1)) * labelLine
                                             + notePadding.height * 2).rounded(.up)))
            notesOn[note.node, default: []].append(index)
        }

        // Groups nest, each after the group it's in, and hold the nodes and
        // groups that name them.
        let groupLine = GraphicText.lineHeight(fonts.node)
        var groupTitles: [[GraphicText.Line]] = []
        for (index, group) in groups.enumerated() {
            if let parent = group.parent, !(0..<index).contains(parent) {
                throw NotDrawn(reason: "the diagram's groups don't nest")
            }
            groupTitles.append(GraphicText.wrap(group.lines, fonts.node, limit: nodeTextLimit))
        }
        for node in graph.nodes {
            if let group = node.group, !groups.indices.contains(group) {
                throw NotDrawn(reason: "the diagram's groups don't nest")
            }
        }
        /// The group a node or group is directly in.
        func parent(of vertex: Int) -> Int? {
            vertex < nodeCount ? graph.nodes[vertex].group : groups[vertex - nodeCount].parent
        }
        /// The groups a node or group is in, outermost first.
        func path(_ vertex: Int) -> [Int] {
            var result: [Int] = []
            var at = parent(of: vertex)
            while let group = at {
                result.append(group)
                at = groups[group].parent
            }
            return result.reversed()
        }

        // The groups edges cross, to or from something inside them.
        var crossed = Set<Int>()
        for edge in graph.edges {
            let vertices = nodeCount + groups.count
            guard (0..<vertices).contains(edge.from), (0..<vertices).contains(edge.to) else {
                throw NotDrawn(reason: "an edge joins nothing drawn")
            }
            if edge.from == edge.to { continue }
            let from = path(edge.from), to = path(edge.to)
            if edge.from >= nodeCount && to.contains(edge.from - nodeCount)
                || edge.to >= nodeCount && from.contains(edge.to - nodeCount) {
                throw NotDrawn(reason: graph.inward)
            }
            var common = 0
            while common < min(from.count, to.count) && from[common] == to[common] { common += 1 }
            crossed.formUnion(from[common...])
            crossed.formUnion(to[common...])
        }

        // Each group flows its own direction, or its parent's when an edge
        // crosses it.
        var directions: [Direction] = []
        for (index, group) in groups.enumerated() {
            let inherited = group.parent.map { directions[$0] } ?? direction
            let flow = crossed.contains(index) ? inherited : group.direction ?? inherited
            directions.append(groupFit == .source ? flow : flow.vertical)
        }

        // Where each node and group is laid out: with the nearest group
        // holding it that no edge crosses, or with the diagram. A group an
        // edge crosses is laid out with what holds it; one none crosses is
        // laid out on its own and placed as one node.
        func unit(_ vertex: Int) -> Int? {
            var at = parent(of: vertex)
            while let group = at, crossed.contains(group) { at = groups[group].parent }
            return at
        }
        func slot(_ unit: Int?) -> Int { unit.map { $0 + 1 } ?? 0 }
        var unitVertices = [[Int]](repeating: [], count: groups.count + 1)
        var unitClusters = [[Int]](repeating: [], count: groups.count + 1)
        var unitEdges = [[Int]](repeating: [], count: groups.count + 1)
        var unitLoops = [[Int]](repeating: [], count: groups.count + 1)
        for node in 0..<nodeCount { unitVertices[slot(unit(node))].append(node) }
        for group in groups.indices {
            if crossed.contains(group) {
                unitClusters[slot(unit(nodeCount + group))].append(group)
            } else {
                unitVertices[slot(unit(nodeCount + group))].append(nodeCount + group)
            }
        }
        // Group indices preserve region declaration order, including those
        // laid out with their parent's graph because a transition crosses them.
        var regions = [[Int]](repeating: [], count: groups.count)
        if groupFit == .stacked {
            for (index, group) in groups.enumerated() where group.region {
                if let parent = group.parent { regions[parent].append(nodeCount + index) }
            }
        }
        for (index, edge) in graph.edges.enumerated() {
            let at = unit(edge.from)
            if edge.from == edge.to {
                unitLoops[slot(at)].append(index)
            } else {
                guard unit(edge.to) == at else { throw NotDrawn(reason: "the diagram's groups don't nest") }
                unitEdges[slot(at)].append(index)
            }
        }
        try budget.check()

        // The diagram's title, above the drawing, wrapped to its width.
        let titleLine = GraphicText.lineHeight(fonts.title)
        func heading(_ layoutSize: CGSize) -> (lines: [GraphicText.Line], size: CGSize, origin: CGPoint) {
            let lines = graph.title.isEmpty ? [] :
                GraphicText.wrap([graph.title], fonts.title, limit: max(240, layoutSize.width))
            let titleWidth = lines.map(\.width).max() ?? 0
            let titleHeight = lines.isEmpty ? 0 : CGFloat(lines.count) * titleLine + titleGap
            let width = max(layoutSize.width, titleWidth) + margin * 2
            let height = layoutSize.height + titleHeight + margin * 2
            return (lines, CGSize(width: width, height: height),
                    CGPoint(x: margin + (width - margin * 2 - layoutSize.width) / 2, y: margin + titleHeight))
        }
        /// A group's title's size on the drawing.
        func titleSize(_ group: Int) -> CGSize {
            CGSize(width: groupTitles[group].map(\.width).max() ?? 0,
                   height: CGFloat(groupTitles[group].count) * groupLine)
        }

        /// Draws a group's frame and its title at its top left. A frame is
        /// pointed at by its title and along its outline, so what it holds
        /// can still be pointed at.
        func addFrame(_ drawing: inout Drawing, _ group: Int, _ frame: CGRect) {
            if groups[group].region {
                drawing.frames.append(.region(frame))
                return
            }
            drawing.frames.append(.frame(frame))
            if !groupTitles[group].isEmpty {
                let title = CGRect(origin: CGPoint(x: frame.minX + framePadding, y: frame.minY + framePadding),
                                   size: titleSize(group))
                drawing.hits.append(MermaidGraphic.Hit(part: groups[group].part, shape: .box(title)))
                for (row, line) in groupTitles[group].enumerated() {
                    drawing.shapes.append(.text(line.text, at: CGPoint(
                        x: title.minX + line.width / 2, y: title.minY + groupLine * (CGFloat(row) + 0.5)), .group))
                }
            }
            drawing.hits.append(MermaidGraphic.Hit(part: groups[group].part, shape: .line([
                CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY),
                CGPoint(x: frame.maxX, y: frame.maxY), CGPoint(x: frame.minX, y: frame.maxY),
                CGPoint(x: frame.minX, y: frame.minY),
            ])))
        }
        /// Draws what is laid out with a group no edge crosses, within its
        /// frame, or with the diagram: the groups it holds that no edge
        /// crosses drawn first.
        func draw(_ unit: Int?) throws -> Drawing {
            try budget.check()
            let way = unit.map { directions[$0] } ?? direction
            let sideways = way.sideways
            let vertices = unitVertices[slot(unit)]
            var children: [Int: Drawing] = [:]
            for vertex in vertices where vertex >= nodeCount {
                children[vertex - nodeCount] = try draw(vertex - nodeCount)
            }

            // Regions that no transition crosses are independent drawings.
            // Center them in a single column rather than letting separate
            // ranks drift apart as the general graph layout balances edges.
            if let group = unit, regions[group].count > 1, regions[group] == vertices,
               unitEdges[slot(unit)].isEmpty, unitLoops[slot(unit)].isEmpty {
                let drawings = vertices.map { children[$0 - nodeCount]! }
                let title = titleSize(group)
                let width = max(title.width, drawings.map(\.size.width).max() ?? 0) + 2 * framePadding
                let gap = LayeredLayout.Style.compact.nodeGap
                let top = framePadding + (title.height == 0 ? 0 : title.height + frameTitleGap)
                let height = top + drawings.map(\.size.height).reduce(0, +) + CGFloat(drawings.count - 1) * gap + framePadding
                var drawing = Drawing(size: CGSize(width: width, height: height))
                addFrame(&drawing, group, CGRect(origin: .zero, size: drawing.size))
                var y = top
                for child in drawings {
                    drawing.add(child, at: CGPoint(x: (width - child.size.width) / 2, y: y))
                    y += child.size.height + gap
                }
                return drawing
            }

            // A group with nothing in it is its frame around its title.
            if vertices.isEmpty {
                var drawing = Drawing(size: .zero)
                guard let group = unit else { return drawing }
                let title = titleSize(group)
                drawing.size = CGSize(width: title.width + framePadding * 2, height: title.height + framePadding * 2)
                addFrame(&drawing, group, CGRect(origin: .zero, size: drawing.size))
                return drawing
            }

            /// A size on the drawing in layout's terms: across, then along.
            func turned(_ size: CGSize) -> CGSize { sideways ? CGSize(width: size.height, height: size.width) : size }

            /// A node's outline in layout's terms.
            func outline(_ shape: MermaidGraphic.NodeShape) -> LayeredLayout.Outline {
                switch shape {
                case .box, .bar, .actor: .box
                case .dot, .ring, .circle: .ellipse
                case .diamond: .diamond
                // A stadium's ends are its left and right sides.
                case .stadium: .capsule(alongEnds: sideways)
                // A cylinder's ends are its top and bottom.
                case .cylinder(let depth): .cylinder(depth: depth, alongEnds: !sideways)
                }
            }
            /// A node's size on the drawing: a bar's lies across the flow.
            func drawnSize(_ node: Int) -> CGSize {
                graph.nodes[node].shape == .bar ? turned(sizes[node]) : sizes[node]
            }
            /// A vertex's size on the drawing and its outline in layout's
            /// terms.
            func extent(_ vertex: Int) -> (CGSize, LayeredLayout.Outline) {
                vertex < nodeCount ? (drawnSize(vertex), outline(graph.nodes[vertex].shape))
                    : (children[vertex - nodeCount]!.size, .box)
            }

            // The clusters: the group itself, holding everything, then the
            // groups edges cross laid out with it.
            let clusterGroups = (unit.map { [$0] } ?? []) + unitClusters[slot(unit)]
            var clusterIndex: [Int: Int] = [:]
            for (index, group) in clusterGroups.enumerated() { clusterIndex[group] = index }
            var localIndex: [Int: Int] = [:]
            for (index, vertex) in vertices.enumerated() { localIndex[vertex] = index }
            let n = vertices.count
            /// Where an edge's end is laid out: a vertex, or a cluster's frame.
            func end(_ vertex: Int) -> Int { localIndex[vertex] ?? n + clusterIndex[vertex - nodeCount]! }

            // Loops on a node, a group placed as one, or a frame are drawn
            // beside it, in room layout keeps there.
            var loops: [Int: [Int]] = [:]
            for edge in unitLoops[slot(unit)] { loops[end(graph.edges[edge].from), default: []].append(edge) }
            func loopBands(_ list: [Int], usePlateHeight: Bool) -> [CGFloat] {
                list.map { edge in
                    plates[edge].map { usePlateHeight ? $0.height : $0.width } ?? loopBand
                }
            }
            func stackSize(_ bands: [CGFloat]) -> CGFloat {
                bands.reduce(0, +) + CGFloat(max(0, bands.count - 1)) * loopPlateGap
            }
            /// How far the curves and their labels reach from the outline.
            /// Rotate the arrangement, not its text, on an end along the flow.
            func loopRoom(_ list: [Int], onEnd: Bool = false) -> CGFloat {
                list.map { edge in
                    let depth = plates[edge].map { onEnd ? turned($0).height : turned($0).width }
                    return loopReach * 0.75 + (depth.map { $0 + 10 } ?? 0) + 4
                }.max() ?? 0
            }

            /// A loop can share the right-note side by keeping its ports,
            /// curves and label bands downstream of that note's connector.
            let noteOffset: CGFloat = 5
            var sharedSide = Set<Int>()
            var loopsBefore = Set<Int>()
            var openEndOverhang: [Int: CGFloat] = [:]
            var nodes: [LayeredLayout.Node] = []
            for (index, vertex) in vertices.enumerated() {
                let (drawn, shape) = extent(vertex)
                let size = turned(drawn)
                let list = loops[index] ?? []
                let loopSide = loopRoom(list)
                let loopStack = stackSize(loopBands(list, usePlateHeight: !sideways))
                var near: CGFloat = 0, after: CGFloat = 0
                var nearStack: CGFloat = 0, afterStack: CGFloat = 0
                for note in notesOn[vertex] ?? [] {
                    let noteSize = turned(noteSizes[note])
                    if graph.notes[note].before {
                        near = max(near, noteLine + noteSize.width)
                        nearStack = max(nearStack, noteSize.height)
                    } else {
                        after = max(after, noteLine + noteSize.width)
                        afterStack = max(afterStack, noteSize.height)
                    }
                }
                let noteStack = max(nearStack, afterStack)
                var node = LayeredLayout.Node(along: size.height, across: size.width, beside: after, near: near,
                                              besideAlong: max(noteStack, loopStack), outline: shape,
                                              cluster: parent(of: vertex).flatMap { clusterIndex[$0] })
                if near > 0 && after > 0 && !list.isEmpty {
                    sharedSide.insert(index)
                    node.beside += loopSide
                    node.besideAlong = max(nearStack, afterStack + 2 * noteOffset,
                                           2 * loopStack, size.height + 2 * loopReach * 0.4)
                    let endStack = stackSize(loopBands(list, usePlateHeight: sideways))
                    let overhang = max(0, endStack / 2 - size.width / 2 + 4)
                    openEndOverhang[index] = overhang
                    node.openEndRoom = .init(beside: after + overhang, near: near + overhang,
                                             along: max(noteStack, size.height + 2 * loopRoom(list, onEnd: true)))
                } else if after > 0 && near == 0 {
                    loopsBefore.insert(index)
                    node.near += loopSide
                } else {
                    node.beside += loopSide
                }
                nodes.append(node)
            }
            var clusters: [LayeredLayout.Cluster] = []
            for (index, group) in clusterGroups.enumerated() {
                let title = titleSize(group)
                var cluster = LayeredLayout.Cluster(parent: index == 0 && unit != nil ? nil
                                                        : groups[group].parent.flatMap { clusterIndex[$0] },
                                                    padding: framePadding)
                // A title sits at its frame's top left: kept first in the
                // rank of placeholders just inside the layer drawn on top,
                // or flowing sideways, in a band above what the frame holds.
                if !groupTitles[group].isEmpty {
                    if sideways {
                        cluster.band = title.height + frameTitleGap
                        cluster.length = title.width + framePadding * 2
                    } else {
                        cluster.title = title
                        cluster.titleAtEnd = way == .up
                    }
                }
                cluster.beside = loopRoom(loops[n + index] ?? [])
                clusters.append(cluster)
            }
            let list = unitEdges[slot(unit)]
            let edges = list.map { edge in
                LayeredLayout.Edge(from: end(graph.edges[edge].from), to: end(graph.edges[edge].to),
                                   label: plates[edge].map(turned))
            }
            var style = compact ? LayeredLayout.Style.compact : .standard
            if list.contains(where: { !graph.edges[$0].fromCount.isEmpty || !graph.edges[$0].toCount.isEmpty }) {
                style.extraLayerGap = 26
            } else if list.contains(where: {
                if case .cardinality = graph.edges[$0].ending { return true }
                return false
            }) {
                style.extraLayerGap = 14
            }
            let stacks = ([unit].compactMap { $0 } + unitClusters[slot(unit)]).compactMap { group -> [Int]? in
                guard regions[group].count > 1 else { return nil }
                return regions[group].map(end)
            }
            let placed = try LayeredLayout.place(nodes, edges, clusters: clusters, stacks: stacks,
                                                style: style, budget: budget)
            try budget.check()

            /// A point in layout's terms on the drawing, from origin.
            var origin = CGPoint.zero
            func map(_ point: CGPoint) -> CGPoint {
                let along = placed.size.height
                let local: CGPoint
                switch way {
                case .down: local = point
                case .up: local = CGPoint(x: point.x, y: along - point.y)
                case .right: local = CGPoint(x: point.y, y: point.x)
                case .left: local = CGPoint(x: along - point.y, y: point.x)
                }
                return CGPoint(x: origin.x + local.x, y: origin.y + local.y)
            }
            /// A rect in layout's terms on the drawing.
            func map(_ rect: CGRect) -> CGRect {
                let a = map(CGPoint(x: rect.minX, y: rect.minY)), b = map(CGPoint(x: rect.maxX, y: rect.maxY))
                return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            }
            // A group's drawing is its frame and what it holds; the
            // diagram's is all it lays out.
            var size = turned(placed.size)
            if unit != nil {
                let frame = map(placed.frames[0])
                size = frame.size
                origin = CGPoint(x: -frame.minX, y: -frame.minY)
            } else {
                origin = heading(size).origin
            }
            /// Curves through waypoints in layout's terms, leaving and
            /// arriving along the flow.
            func curves(_ points: [CGPoint]) -> (CGPoint, [MermaidGraphic.Curve]) {
                var kept: [CGPoint] = []
                for point in points where kept.last.map({ abs($0.x - point.x) > 0.01 || abs($0.y - point.y) > 0.01 }) ?? true {
                    kept.append(point)
                }
                var result: [MermaidGraphic.Curve] = []
                for (from, to) in zip(kept, kept.dropFirst()) {
                    let along: CGFloat = to.y - from.y
                    let reach: CGFloat = along * LayeredLayout.ease(across: to.x - from.x, along: along)
                    result.append(MermaidGraphic.Curve(control1: map(CGPoint(x: from.x, y: from.y + reach)),
                                                       control2: map(CGPoint(x: to.x, y: to.y - reach)), end: map(to)))
                }
                return (map(kept.first ?? .zero), result)
            }

            var drawing = Drawing(size: size)
            // Frames, outer ones first, behind everything.
            for (index, group) in clusterGroups.enumerated() {
                addFrame(&drawing, group, map(placed.frames[index]))
            }

            func addPlate(_ center: CGPoint, _ index: Int) {
                guard let plate = plates[index] else { return }
                let rect = CGRect(x: center.x - plate.width / 2, y: center.y - plate.height / 2,
                                  width: plate.width, height: plate.height)
                drawing.plates.append(.plate(rect))
                for (row, line) in labels[index].enumerated() {
                    drawing.plates.append(.text(line.text, at: CGPoint(x: rect.midX, y: rect.minY + platePadding.height
                                                                           + labelLine * (CGFloat(row) + 0.5)), .label))
                }
                drawing.hits.append(MermaidGraphic.Hit(part: graph.edges[index].part, shape: .box(rect)))
            }

            for (order, index) in list.enumerated() {
                let (start, pieces) = curves(placed.routes[order])
                let edge = MermaidGraphic.Edge(start: start, curves: pieces, part: graph.edges[index].part,
                                               stroke: graph.edges[index].stroke, ending: graph.edges[index].ending,
                                               beginning: graph.edges[index].beginning)
                drawing.lines.append(.edge(edge))
                if graph.edges[index].annotatable {
                    drawing.hits.append(MermaidGraphic.Hit(part: edge.part, shape: .line(edge.points())))
                }
                if let center = placed.labels[order] { addPlate(map(center), index) }
            }
            for (at, list) in loops.sorted(by: { $0.key < $1.key }) {
                // What the loops are on: a vertex, or a frame, in layout's
                // terms.
                let center: CGPoint, size: CGSize, shape: LayeredLayout.Outline
                if at < n {
                    center = placed.centers[at]
                    let (drawn, found) = extent(vertices[at])
                    size = turned(drawn)
                    shape = found
                } else {
                    let frame = placed.frames[at - n]
                    center = CGPoint(x: frame.midX, y: frame.midY)
                    size = frame.size
                    shape = .box
                }
                // Use the same loop geometry on either axis. The text
                // remains upright, even when the curve is turned.
                let openEnd = placed.openEnds[at]
                let onEnd = openEnd != nil
                let offsetNote = sharedSide.contains(at) && !onEnd
                let width = onEnd ? size.height : size.width
                let height = onEnd ? size.width : size.height
                let loopCenter = onEnd ? CGPoint(x: center.y, y: center.x) : center
                func loopPoint(_ point: CGPoint) -> CGPoint {
                    map(onEnd ? CGPoint(x: point.y, y: point.x) : point)
                }
                // A loop leaves and enters the outline a third of its way
                // to either end, or a quarter on a diamond, whose sides
                // slope away from its corner, and its text sits beyond it.
                let half = CGSize(width: size.height / 2, height: size.width / 2)
                let apart = shape == .diamond ? height / 4 : height / 3
                let sign: CGFloat = onEnd ? (openEnd == .upstream ? -1 : 1) : (loopsBefore.contains(at) ? -1 : 1)
                let side = loopCenter.x + sign * width / 2
                let reach = sign * loopReach
                func add(_ index: Int, leave: CGPoint, enter: CGPoint, control1: CGPoint, control2: CGPoint) {
                    let edge = MermaidGraphic.Edge(start: loopPoint(leave), curves: [MermaidGraphic.Curve(
                        control1: loopPoint(control1), control2: loopPoint(control2), end: loopPoint(enter))],
                                                   part: graph.edges[index].part, stroke: graph.edges[index].stroke,
                                                   ending: graph.edges[index].ending,
                                                   beginning: graph.edges[index].beginning)
                    drawing.lines.append(.edge(edge))
                    if graph.edges[index].annotatable {
                        drawing.hits.append(MermaidGraphic.Hit(part: edge.part, shape: .line(edge.points())))
                    }
                }
                func point(_ offset: CGFloat) -> CGPoint {
                    let depth = onEnd ? shape.reachAlong(offset, half: half) : shape.reachAcross(offset, half: half)
                    return CGPoint(x: loopCenter.x + sign * depth, y: loopCenter.y + offset)
                }
                func label(_ index: Int, at level: CGFloat) {
                    guard let plate = plates[index].map(turned) else { return }
                    let depth = onEnd ? plate.height : plate.width
                    addPlate(loopPoint(CGPoint(x: side + reach * 0.75 + sign * (6 + depth / 2), y: level)), index)
                }
                if list.count == 1 && !offsetNote {
                    let index = list[0]
                    let leave = point(-apart), enter = point(apart)
                    add(index, leave: leave, enter: enter, control1: CGPoint(x: side + reach, y: leave.y - loopReach * 0.4),
                        control2: CGPoint(x: side + reach, y: enter.y + loopReach * 0.4))
                    label(index, at: loopCenter.y)
                    continue
                }
                // Stacked loops leave and enter at separate ports and reach
                // out to separate label bands. On the shared side, keep the
                // whole stack beyond the offset note connector.
                let bands = loopBands(list, usePlateHeight: onEnd ? sideways : !sideways)
                var bandTop = loopCenter.y - (offsetNote ? 0 : stackSize(bands) / 2)
                let first = offsetNote ? 0 : -apart
                let step = (apart - first) / CGFloat(2 * list.count - 1)
                for (order, index) in list.enumerated() {
                    let middle = bandTop + bands[order] / 2
                    bandTop += bands[order] + loopPlateGap
                    let leave = point(first + CGFloat(2 * order) * step)
                    let enter = point(first + CGFloat(2 * order + 1) * step)
                    // The curve is furthest out, three quarters of its
                    // reach, level with its band's middle.
                    let level = (8 * middle - leave.y - enter.y) / 6
                    let bend = min(loopReach * 0.4, max(2, bands[order] / 2 - 1))
                    let upper = offsetNote ? max(loopCenter.y, level - bend) : level - bend
                    add(index, leave: leave, enter: enter, control1: CGPoint(x: side + reach, y: upper),
                        control2: CGPoint(x: side + reach, y: max(upper, level + bend)))
                    label(index, at: middle)
                }
            }
            // Keep notes on their requested sides. If the right note shares
            // a side with loops, offset its connector's port and box together.
            for (index, vertex) in vertices.enumerated() {
                for note in notesOn[vertex] ?? [] {
                    let center = placed.centers[index]
                    let sizeInFlow = turned(drawnSize(vertex))
                    let half = sizeInFlow.width / 2
                    let noteSize = turned(noteSizes[note])
                    let before = graph.notes[note].before
                    let sharesLoop = !before && sharedSide.contains(index) && placed.openEnds[index] == nil
                    let offset = sharesLoop ? -min(noteOffset, sizeInFlow.height / 4) : 0
                    let past = placed.openEnds[index] != nil ? openEndOverhang[index, default: 0]
                        : (sharesLoop ? loopRoom(loops[index] ?? []) : 0)
                    let level = center.y + offset
                    let sign: CGFloat = before ? -1 : 1
                    let to = CGPoint(x: center.x + sign * (half + past + noteLine), y: level)
                    let middle = map(CGPoint(x: to.x + sign * noteSize.width / 2, y: level))
                    let size = noteSizes[note]
                    let rect = CGRect(x: middle.x - size.width / 2, y: middle.y - size.height / 2,
                                      width: size.width, height: size.height)
                    let part = graph.notes[note].part
                    let depth = nodes[index].outline.reachAcross(offset, half: CGSize(width: sizeInFlow.height / 2, height: half))
                    let start = map(CGPoint(x: center.x + sign * depth, y: level)), end = map(to)
                    let line = MermaidGraphic.Edge(start: start, curves: [MermaidGraphic.Curve(
                        control1: CGPoint(x: start.x + (end.x - start.x) / 3, y: start.y + (end.y - start.y) / 3),
                        control2: CGPoint(x: start.x + (end.x - start.x) * 2 / 3, y: start.y + (end.y - start.y) * 2 / 3),
                        end: end)], part: part, stroke: .dotted, ending: .none)
                    drawing.lines.append(.edge(line))
                    drawing.shapes.append(.note(rect))
                    let top = rect.midY - CGFloat(noteTexts[note].count) * labelLine / 2
                    for (row, text) in noteTexts[note].enumerated() {
                        drawing.shapes.append(.text(text.text, at: CGPoint(
                            x: rect.midX, y: top + labelLine * (CGFloat(row) + 0.5)), .note))
                    }
                    drawing.hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
                    drawing.hits.append(MermaidGraphic.Hit(part: part, shape: .line([start, end])))
                }
            }
            for (index, vertex) in vertices.enumerated() {
                let center = map(placed.centers[index])
                if vertex >= nodeCount {
                    let child = children[vertex - nodeCount]!
                    drawing.add(child, at: CGPoint(x: center.x - child.size.width / 2, y: center.y - child.size.height / 2))
                    continue
                }
                let size = drawnSize(vertex)
                let rect = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                  width: size.width, height: size.height)
                let part = graph.nodes[vertex].part
                let shape = graph.nodes[vertex].shape
                drawing.shapes.append(.node(shape, rect))
                switch shape {
                case .dot, .ring, .bar:
                    drawing.hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect.insetBy(dx: -3, dy: -3))))
                case .box, .stadium, .circle, .cylinder, .diamond, .actor:
                    if !sections[vertex].isEmpty {
                        var y = rect.minY + padding.height
                        for line in texts[vertex] {
                            drawing.shapes.append(.text(line.text, at: CGPoint(x: center.x, y: y + nodeLine / 2), .node))
                            y += nodeLine
                        }
                        y += padding.height
                        for section in sections[vertex] {
                            drawing.shapes.append(.rule(CGPoint(x: rect.minX, y: y), CGPoint(x: rect.maxX, y: y)))
                            y += sectionPadding
                            for line in section {
                                drawing.shapes.append(.text(line.text, at: CGPoint(
                                    x: rect.minX + padding.width + line.width / 2, y: y + nodeLine / 2), .node))
                                y += nodeLine
                            }
                            y += sectionPadding
                        }
                        drawing.hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
                        continue
                    }
                    // A cylinder's text sits in its body, below its top.
                    var middle = center.y
                    if case .cylinder(let depth) = shape { middle += depth / 2 }
                    let top = middle - CGFloat(texts[vertex].count) * nodeLine / 2
                    for (row, line) in texts[vertex].enumerated() {
                        drawing.shapes.append(.text(line.text, at: CGPoint(
                            x: center.x, y: top + nodeLine * (CGFloat(row) + 0.5)), .node))
                    }
                    drawing.hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
                }
            }
            try addMultiplicities(to: &drawing, graph: graph, font: fonts.label, budget: budget)
            return drawing
        }
        let drawing = try draw(nil)

        // The title, above the drawing.
        let (titleLines, whole, _) = heading(drawing.size)
        let width = whole.width, height = whole.height
        if width > maxSide || height > maxSide || width * height > maxArea {
            throw NotDrawn(reason: "the diagram is too large to draw")
        }
        var titles: [MermaidGraphic.Element] = []
        for (row, line) in titleLines.enumerated() {
            titles.append(.text(line.text, at: CGPoint(x: width / 2, y: margin + titleLine * (CGFloat(row) + 0.5)), .title))
        }

        // Loops and curves can bulge past the room layout kept for them;
        // the drawing grows to hold everything drawn, a margin around it.
        let elements = drawing.frames + drawing.lines + drawing.plates + drawing.shapes + titles
        let drawn = elements.reduce(CGRect(x: margin, y: margin, width: width - margin * 2, height: height - margin * 2)) {
            $0.union($1.extent)
        }
        let shift = CGVector(dx: max(0, margin - drawn.minX), dy: max(0, margin - drawn.minY))
        let size = CGSize(width: (max(width, drawn.maxX + margin) + shift.dx).rounded(.up),
                          height: (max(height, drawn.maxY + margin) + shift.dy).rounded(.up))
        if size.width > maxSide || size.height > maxSide || size.width * size.height > maxArea {
            throw NotDrawn(reason: "the diagram is too large to draw")
        }
        return MermaidGraphic(size: size, elements: elements.map { $0.moved(by: shift) },
                              hits: drawing.hits.map { $0.moved(by: shift) }, summary: graph.summary)
    }
}
