import CoreGraphics
import CoreText
import Foundation
import KitMermaid

/// A graph-shaped diagram laid out with the layered layout as a graphic
/// (ADR 0092): nodes in their shapes, curved edges in their strokes with
/// their own ending each, edge text on plates, wrapped rather than cut,
/// loops beside their node, and a title above. Each diagram type that is a graph describes itself as
/// a `Graph` and is drawn by it.
enum LayeredGraphic {
    /// The way edges flow.
    enum Direction: Equatable {
        case down, up, right, left

        var sideways: Bool { self == .right || self == .left }
    }

    struct Node {
        var shape: MermaidGraphic.NodeShape
        /// The text drawn in it, a line each, wrapped to fit; none for a dot
        /// or a ring.
        var lines: [String]
        var part: Part
    }

    struct Edge {
        /// Indexes of the nodes it leaves and enters.
        var from: Int
        var to: Int
        /// Its text, a line each, wrapped to fit, or none.
        var lines: [String]
        var part: Part
        var stroke = MermaidGraphic.Stroke.solid
        var ending = MermaidGraphic.Ending.arrow
    }

    struct Graph {
        var nodes: [Node]
        var edges: [Edge]
        var title: String
        /// What the diagram is, for VoiceOver.
        var summary: String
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
    /// The radius of a dot and of a ring.
    static let dotRadius: CGFloat = 7
    static let ringRadius: CGFloat = 9
    /// Space around an edge's text on its plate.
    static let platePadding = CGSize(width: 6, height: 3)
    /// How far a loop on a node reaches past it, and how much further each
    /// later loop on the same node reaches.
    static let loopReach: CGFloat = 26
    static let loopStep: CGFloat = 16
    /// Space between the texts of loops on one node, stacked beside it.
    static let loopPlateGap: CGFloat = 4
    /// Space around the drawing, and between the title and the drawing.
    static let margin: CGFloat = 6
    static let titleGap: CGFloat = 12
    /// The largest drawing, by side and by area, in points: small enough
    /// that both apps can draw it whole as an image at 1x, margins included,
    /// within their 8,192-pixel side and 16-million-pixel limits.
    static let maxSide: CGFloat = 8_000
    static let maxArea: CGFloat = 15_000_000

    /// The graph drawn flowing direction. A compact graphic is for a narrow
    /// column: text the same size, wrapped sooner, with edge texts between
    /// the same layers staggered along the flow rather than set side by
    /// side, and closer spacing.
    static func make(_ graph: Graph, fonts: MermaidGraphic.Fonts, direction: Direction,
                     compact: Bool = false, budget: LayoutBudget) throws -> MermaidGraphic {
        let sideways = direction.sideways
        let padding = compact ? Self.compactPadding : Self.padding
        let nodeTextLimit = compact ? Self.compactTextLimit : Self.nodeTextLimit
        let labelTextLimit = compact ? Self.compactTextLimit : Self.labelTextLimit
        let nodeLine = GraphicText.lineHeight(fonts.node)
        let labelLine = GraphicText.lineHeight(fonts.label)

        // Each node's text and size on the drawing.
        var texts: [[GraphicText.Line]] = []
        var sizes: [CGSize] = []
        for node in graph.nodes {
            let round = switch node.shape {
            case .circle, .diamond: true
            default: false
            }
            let lines = GraphicText.wrap(node.lines, fonts.node, limit: round ? min(nodeTextLimit, roundTextLimit)
                                                                                : nodeTextLimit)
            let widest = lines.map(\.width).max() ?? 0
            let tall = CGFloat(max(lines.count, 1)) * nodeLine
            texts.append(lines)
            switch node.shape {
            case .dot:
                texts[texts.count - 1] = []
                sizes.append(CGSize(width: dotRadius * 2, height: dotRadius * 2))
            case .ring:
                texts[texts.count - 1] = []
                sizes.append(CGSize(width: ringRadius * 2, height: ringRadius * 2))
            case .box:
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

        /// A size on the drawing in layout's terms: across, then along.
        func turned(_ size: CGSize) -> CGSize { sideways ? CGSize(width: size.height, height: size.width) : size }

        /// A node's outline in layout's terms.
        func outline(_ shape: MermaidGraphic.NodeShape) -> LayeredLayout.Outline {
            switch shape {
            case .box: .box
            case .dot, .ring, .circle: .ellipse
            case .diamond: .diamond
            // A stadium's ends are its left and right sides.
            case .stadium: .capsule(alongEnds: sideways)
            // A cylinder's ends are its top and bottom.
            case .cylinder(let depth): .cylinder(depth: depth, alongEnds: !sideways)
            }
        }

        // Loops on a node are drawn beside it, in room layout keeps there.
        var loops: [Int: [Int]] = [:]
        var edges: [LayeredLayout.Edge] = []
        var routed: [Int] = []
        for (index, edge) in graph.edges.enumerated() {
            if edge.from == edge.to {
                loops[edge.from, default: []].append(index)
            } else {
                edges.append(LayeredLayout.Edge(from: edge.from, to: edge.to, label: plates[index].map(turned)))
                routed.append(index)
            }
        }
        var nodes: [LayeredLayout.Node] = []
        for (index, node) in graph.nodes.enumerated() {
            let size = turned(sizes[index])
            // A node's loops nest, each reaching further; their texts are
            // stacked beyond the outermost, in the loops' order.
            let list = loops[index] ?? []
            let outer = loopReach + CGFloat(max(0, list.count - 1)) * loopStep
            var room: CGFloat = 0
            var stack: CGFloat = 0
            for edge in list {
                let plate = plates[edge].map(turned)
                room = max(room, outer * 0.75 + (plate.map { $0.width + 10 } ?? 0) + 4)
                if let plate { stack += (stack > 0 ? loopPlateGap : 0) + plate.height }
            }
            nodes.append(LayeredLayout.Node(along: size.height, across: size.width, beside: room, besideAlong: stack,
                                            outline: outline(node.shape)))
        }
        let placed = try LayeredLayout.place(nodes, edges, style: compact ? .compact : .standard, budget: budget)
        try budget.check()

        // The title, above the drawing.
        let layoutSize = turned(placed.size)
        let titleLines = graph.title.isEmpty ? [] :
            GraphicText.wrap([graph.title], fonts.title, limit: max(240, layoutSize.width))
        let titleLine = GraphicText.lineHeight(fonts.title)
        let titleWidth = titleLines.map(\.width).max() ?? 0
        let titleHeight = titleLines.isEmpty ? 0 : CGFloat(titleLines.count) * titleLine + titleGap
        let width = max(layoutSize.width, titleWidth) + margin * 2
        let height = layoutSize.height + titleHeight + margin * 2
        if width > maxSide || height > maxSide || width * height > maxArea {
            throw NotDrawn(reason: "the diagram is too large to draw")
        }
        let origin = CGPoint(x: margin + (width - margin * 2 - layoutSize.width) / 2, y: margin + titleHeight)

        /// A point in layout's terms on the drawing.
        func map(_ point: CGPoint) -> CGPoint {
            let along = placed.size.height
            let local: CGPoint
            switch direction {
            case .down: local = point
            case .up: local = CGPoint(x: point.x, y: along - point.y)
            case .right: local = CGPoint(x: point.y, y: point.x)
            case .left: local = CGPoint(x: along - point.y, y: point.x)
            }
            return CGPoint(x: origin.x + local.x, y: origin.y + local.y)
        }
        /// Curves through waypoints in layout's terms, leaving and arriving
        /// along the flow.
        func curves(_ points: [CGPoint]) -> (CGPoint, [MermaidGraphic.Curve]) {
            var kept: [CGPoint] = []
            for point in points where kept.last.map({ abs($0.x - point.x) > 0.01 || abs($0.y - point.y) > 0.01 }) ?? true {
                kept.append(point)
            }
            var result: [MermaidGraphic.Curve] = []
            for (from, to) in zip(kept, kept.dropFirst()) {
                let half = (to.y - from.y) / 2
                result.append(MermaidGraphic.Curve(control1: map(CGPoint(x: from.x, y: from.y + half)),
                                                   control2: map(CGPoint(x: to.x, y: to.y - half)), end: map(to)))
            }
            return (map(kept.first ?? .zero), result)
        }

        var lines: [MermaidGraphic.Element] = []
        var platesDrawn: [MermaidGraphic.Element] = []
        var shapes: [MermaidGraphic.Element] = []
        var hits: [MermaidGraphic.Hit] = []

        func addPlate(_ center: CGPoint, _ index: Int) {
            guard let plate = plates[index] else { return }
            let rect = CGRect(x: center.x - plate.width / 2, y: center.y - plate.height / 2,
                              width: plate.width, height: plate.height)
            platesDrawn.append(.plate(rect))
            for (row, line) in labels[index].enumerated() {
                platesDrawn.append(.text(line.text, at: CGPoint(x: rect.midX, y: rect.minY + platePadding.height
                                                                     + labelLine * (CGFloat(row) + 0.5)), .label))
            }
            hits.append(MermaidGraphic.Hit(part: graph.edges[index].part, shape: .box(rect)))
        }

        for (order, index) in routed.enumerated() {
            let (start, pieces) = curves(placed.routes[order])
            let edge = MermaidGraphic.Edge(start: start, curves: pieces, part: graph.edges[index].part,
                                           stroke: graph.edges[index].stroke, ending: graph.edges[index].ending)
            lines.append(.edge(edge))
            hits.append(MermaidGraphic.Hit(part: edge.part, shape: .line(edge.points())))
            if let center = placed.labels[order] { addPlate(map(center), index) }
        }
        for (node, list) in loops.sorted(by: { $0.key < $1.key }) {
            let center = placed.centers[node]
            let size = turned(sizes[node])
            let outer = loopReach + CGFloat(list.count - 1) * loopStep
            let stack = list.compactMap { plates[$0].map(turned)?.height }
            var plateTop = center.y - (stack.reduce(0, +) + CGFloat(max(0, stack.count - 1)) * loopPlateGap) / 2
            // A loop leaves and enters the node's outline a third of its
            // way to either end, or a quarter on a diamond, whose sides
            // slope away from its corner.
            let shape = outline(graph.nodes[node].shape)
            let half = CGSize(width: size.height / 2, height: size.width / 2)
            let apart = shape == .diamond ? size.height / 4 : size.height / 3
            for (order, index) in list.enumerated() {
                let reach = loopReach + CGFloat(order) * loopStep
                let side = center.x + size.width / 2
                let leave = CGPoint(x: center.x + shape.reachAcross(-apart, half: half), y: center.y - apart)
                let enter = CGPoint(x: center.x + shape.reachAcross(apart, half: half), y: center.y + apart)
                let edge = MermaidGraphic.Edge(start: map(leave), curves: [MermaidGraphic.Curve(
                    control1: map(CGPoint(x: side + reach, y: leave.y - reach * 0.4)),
                    control2: map(CGPoint(x: side + reach, y: enter.y + reach * 0.4)), end: map(enter))],
                                               part: graph.edges[index].part, stroke: graph.edges[index].stroke,
                                               ending: graph.edges[index].ending)
                lines.append(.edge(edge))
                hits.append(MermaidGraphic.Hit(part: edge.part, shape: .line(edge.points())))
                if let plate = plates[index].map(turned) {
                    addPlate(map(CGPoint(x: side + outer * 0.75 + 6 + plate.width / 2, y: plateTop + plate.height / 2)),
                             index)
                    plateTop += plate.height + loopPlateGap
                }
            }
        }
        for (index, node) in graph.nodes.enumerated() {
            let center = map(placed.centers[index])
            let size = sizes[index]
            let rect = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                              width: size.width, height: size.height)
            shapes.append(.node(node.shape, rect))
            switch node.shape {
            case .dot, .ring:
                hits.append(MermaidGraphic.Hit(part: node.part, shape: .box(rect.insetBy(dx: -3, dy: -3))))
            case .box, .stadium, .circle, .cylinder, .diamond:
                // A cylinder's text sits in its body, below its top.
                var middle = center.y
                if case .cylinder(let depth) = node.shape { middle += depth / 2 }
                let top = middle - CGFloat(texts[index].count) * nodeLine / 2
                for (row, line) in texts[index].enumerated() {
                    shapes.append(.text(line.text, at: CGPoint(x: center.x, y: top + nodeLine * (CGFloat(row) + 0.5)),
                                        .node))
                }
                hits.append(MermaidGraphic.Hit(part: node.part, shape: .box(rect)))
            }
        }
        var titles: [MermaidGraphic.Element] = []
        for (row, line) in titleLines.enumerated() {
            titles.append(.text(line.text, at: CGPoint(x: width / 2, y: margin + titleLine * (CGFloat(row) + 0.5)), .title))
        }

        // Loops and curves can bulge past the room layout kept for them;
        // the drawing grows to hold everything drawn, a margin around it.
        let elements = lines + platesDrawn + shapes + titles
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
                              hits: hits.map { $0.moved(by: shift) }, summary: graph.summary)
    }
}
