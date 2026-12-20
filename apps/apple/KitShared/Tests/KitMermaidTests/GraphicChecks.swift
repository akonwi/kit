import CoreGraphics
import Foundation
import KitMermaid
@testable import KitMermaidScene
import Testing

/// The checks ADR 0092 asks of every graph drawn as a graphic, made as a
/// reader would make them: every part can be pointed at, nothing is drawn
/// over a node or another edge's text, every edge runs from its source's
/// outline to its target's without crossing another node or text,
/// everything drawn is inside the drawing, and no text is cut. Each diagram
/// type drawn by `LayeredGraphic` runs them on every fixture.
enum GraphicChecks {
    /// Where each node's part is drawn, from the graphic's hit boxes.
    static func nodeBoxes(_ graph: LayeredGraphic.Graph, _ graphic: MermaidGraphic) -> [Part: CGRect] {
        let parts = Set(graph.nodes.map(\.part))
        var result: [Part: CGRect] = [:]
        for hit in graphic.hits {
            if case .box(let rect) = hit.shape, parts.contains(hit.part) { result[hit.part] = rect }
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

    /// A node's outline as drawn: its shape in its rectangle.
    struct Outline: CustomStringConvertible {
        let shape: MermaidGraphic.NodeShape
        let rect: CGRect

        /// Whether point lies on the outline, within the width of a line.
        func isOn(_ point: CGPoint, within reach: CGFloat = 1.5) -> Bool {
            guard rect.insetBy(dx: -reach, dy: -reach).contains(point) else { return false }
            let dx = point.x - rect.midX, dy = point.y - rect.midY
            let a = rect.width / 2, b = rect.height / 2
            switch shape {
            case .box, .bar, .actor:
                let inside = min(point.x - rect.minX, rect.maxX - point.x, point.y - rect.minY, rect.maxY - point.y)
                return inside <= reach
            case .dot, .ring, .circle:
                return abs(hypot(dx, dy) - a) <= reach
            case .stadium:
                // Its distance from the segment between its ends' centers is
                // its radius.
                let flat = a - b
                let along = max(-flat, min(flat, dx))
                return abs(hypot(dx - along, dy) - b) <= reach
            case .diamond:
                // Scaled from how far |x|/a + |y|/b is from one to a distance
                // across the side.
                return abs(abs(dx) / a + abs(dy) / b - 1) * a * b / hypot(a, b) <= reach
            case .cylinder(let depth):
                if abs(abs(dx) - a) <= reach && abs(dy) <= b - depth + reach { return true }
                guard abs(dx) <= a else { return false }
                let rise = depth * max(0, 1 - (dx / a) * (dx / a)).squareRoot()
                return abs(point.y - (rect.minY + depth - rise)) <= reach
                    || abs(point.y - (rect.maxY - depth + rise)) <= reach
            }
        }

        /// Whether point lies inside the outline, further than margin from it.
        func contains(_ point: CGPoint, margin: CGFloat = 1) -> Bool {
            let dx = abs(point.x - rect.midX), dy = abs(point.y - rect.midY)
            let a = rect.width / 2, b = rect.height / 2
            guard dx < a - margin, dy < b - margin else { return false }
            switch shape {
            case .box, .bar, .actor: return true
            case .dot, .ring, .circle: return hypot(dx, dy) < a - margin
            case .stadium: return hypot(dx - min(dx, a - b), dy) < b - margin
            case .diamond: return (dx / a + dy / b - 1) * a * b / hypot(a, b) < -margin
            case .cylinder(let depth):
                // Below its top's far half and above its bottom's near half.
                let rise = depth * max(0, 1 - (dx / a) * (dx / a)).squareRoot()
                return dy < b - depth + rise - margin
            }
        }

        var description: String { "\(shape) \(rect)" }
    }

    /// Each node's outline, in the graph's order: the shape drawn where its
    /// part is pointed at.
    static func outlines(_ graph: LayeredGraphic.Graph, _ graphic: MermaidGraphic) -> [Outline] {
        let boxes = nodeBoxes(graph, graphic)
        let drawn = graphic.elements.compactMap { element -> Outline? in
            guard case .node(let shape, let rect) = element else { return nil }
            return Outline(shape: shape, rect: rect)
        }
        return graph.nodes.compactMap { node in
            guard let box = boxes[node.part] else { return nil }
            return drawn.first { abs($0.rect.midX - box.midX) < 0.01 && abs($0.rect.midY - box.midY) < 0.01 }
        }
    }

    /// Each group's frame, in the graph's order: a titled group's from the
    /// outline its part is pointed at along.
    static func frames(_ graph: LayeredGraphic.Graph, _ graphic: MermaidGraphic) -> [CGRect?] {
        let boxes = nodeBoxes(graph, graphic)
        let regions = graphic.elements.compactMap { element -> CGRect? in
            if case .region(let rect) = element { return rect }
            return nil
        }
        var frames = graph.groups.map { group in group.region ? nil : pointedFrame(group, graphic) }
        // A region isn't pointed at: its frame is the smallest dashed one
        // around every node and frame it holds.
        for index in graph.groups.indices.reversed() where graph.groups[index].region {
            let nodes = graph.nodes.indices.filter { graph.nodes[$0].group == index }
                .compactMap { boxes[graph.nodes[$0].part] }
            let held = graph.groups.indices.filter { graph.groups[$0].parent == index }
            let inner = held.compactMap { frames[$0] }
            guard !nodes.isEmpty || !inner.isEmpty, inner.count == held.count else { continue }
            frames[index] = regions.filter { rect in (nodes + inner).allSatisfy { rect.contains($0) } }
                .min { $0.width * $0.height < $1.width * $1.height }
        }
        return frames
    }

    /// The frame drawn around a titled group, found where it's pointed at.
    static func pointedFrame(_ group: LayeredGraphic.Group, _ graphic: MermaidGraphic) -> CGRect? {
        for hit in graphic.hits where hit.part == group.part {
            if case .line(let points) = hit.shape, points.count == 5 {
                return CGRect(x: points[0].x, y: points[0].y, width: points[2].x - points[0].x,
                              height: points[2].y - points[0].y)
            }
        }
        return nil
    }

    /// What a node or group is in: every group holding it, innermost first.
    static func holders(_ graph: LayeredGraphic.Graph, _ vertex: Int) -> [Int] {
        var result: [Int] = []
        var at = vertex < graph.nodes.count ? graph.nodes[vertex].group : graph.groups[vertex - graph.nodes.count].parent
        while let group = at {
            result.append(group)
            at = graph.groups[group].parent
        }
        return result
    }

    /// The words of the text drawn in a role, in drawing order.
    static func words(_ graphic: MermaidGraphic, _ role: MermaidGraphic.TextRole) -> [String] {
        var drawn: [String] = []
        for case .text(let text, at: _, let found) in graphic.elements where found == role {
            drawn += text.split(separator: " ").map(String.init)
        }
        return drawn
    }

    /// Checks graphic, drawn from graph, as a reader would. label names the
    /// layout in failures, such as its fixture and direction.
    static func expectReadable(_ graph: LayeredGraphic.Graph, _ graphic: MermaidGraphic, _ label: String,
                               sourceLocation: SourceLocation = #_sourceLocation) {
        let boxes = nodeBoxes(graph, graphic)
        let plates = plates(graphic)
        let edges = edges(graphic)
        let outlines = outlines(graph, graphic)
        let frames = frames(graph, graphic)
        #expect(outlines.count == graph.nodes.count, "\(label): \(outlines.count) nodes drawn",
                sourceLocation: sourceLocation)
        /// The outline an edge's end meets: a node's, or a group's frame.
        func outline(_ vertex: Int) -> Outline? {
            if vertex < graph.nodes.count { return outlines.indices.contains(vertex) ? outlines[vertex] : nil }
            return frames[vertex - graph.nodes.count].map { Outline(shape: .box(radius: 0), rect: $0) }
        }
        let edgeParts = Set(graph.edges.map(\.part))
        let platesByPart = graphic.hits.compactMap { hit -> (Part, CGRect)? in
            guard edgeParts.contains(hit.part), case .box(let rect) = hit.shape else { return nil }
            return (hit.part, rect)
        }
        let noteBoxes = notes(graph, graphic)

        // Every part is drawn, once in the list of parts, and can be
        // pointed at.
        #expect(Set(graphic.parts) == Set(graph.nodes.map(\.part) + graph.edges.map(\.part) + graph.groups.map(\.part)
                                              + graph.notes.map(\.part)),
                "\(label): parts", sourceLocation: sourceLocation)
        for node in graph.nodes {
            guard let box = boxes[node.part] else {
                Issue.record("\(label): \(node.part) has no box", sourceLocation: sourceLocation)
                continue
            }
            #expect(graphic.part(at: CGPoint(x: box.midX, y: box.midY)) == node.part,
                    "\(label): \(node.part) at its center", sourceLocation: sourceLocation)
        }
        for edge in graph.edges {
            guard let line = edges.first(where: { $0.part == edge.part }) else {
                Issue.record("\(label): \(edge.part) has no line", sourceLocation: sourceLocation)
                continue
            }
            let reached = line.points().contains { graphic.part(at: $0) == edge.part }
                || graphic.hits.contains { hit in
                    guard hit.part == edge.part, case .box(let rect) = hit.shape else { return false }
                    return graphic.part(at: CGPoint(x: rect.midX, y: rect.midY)) == edge.part
                }
            #expect(reached, "\(label): \(edge.part) can't be pointed at", sourceLocation: sourceLocation)

            // It runs from its source's outline to its target's.
            if let from = outline(edge.from), let to = outline(edge.to) {
                #expect(from.isOn(line.start),
                        "\(label): \(edge.part) starts at \(line.start), not on \(from)", sourceLocation: sourceLocation)
                #expect(to.isOn(line.head.tip),
                        "\(label): \(edge.part) ends at \(line.head.tip), not on \(to)", sourceLocation: sourceLocation)
            }

            // On its way it passes over no other node, nor back over its
            // own ends, and over no other edge's text; its own text's plate
            // sits on it.
            let points = line.points(steps: 24)
            for (index, outline) in outlines.enumerated() {
                if let point = points.first(where: { outline.contains($0) }) {
                    Issue.record("\(label): \(edge.part) crosses \(graph.nodes[index].part) at \(point)",
                                 sourceLocation: sourceLocation)
                }
            }
            for (part, plate) in platesByPart where part != edge.part {
                let inner = plate.insetBy(dx: 1, dy: 1)
                if let point = points.first(where: inner.contains) {
                    Issue.record("\(label): \(edge.part) runs under \(part)'s text at \(point)",
                                 sourceLocation: sourceLocation)
                }
            }
            for (part, note) in noteBoxes {
                if let point = points.first(where: note.insetBy(dx: 1, dy: 1).contains) {
                    Issue.record("\(label): \(edge.part) runs under \(part) at \(point)", sourceLocation: sourceLocation)
                }
            }

            // It stays inside every frame holding both its ends, keeps out
            // of every frame holding neither, crosses once each frame
            // holding one end, out of it from its source or into it to its
            // target, and runs under no group's title. Its text sits as its
            // line does: inside the frames holding both its ends, out of
            // the rest.
            let fromHolders = Set(holders(graph, edge.from)), toHolders = Set(holders(graph, edge.to))
            let ownPlates = platesByPart.filter { $0.0 == edge.part }.map(\.1)
            for (index, frame) in frames.enumerated() {
                guard let frame else { continue }
                let group = graph.groups[index]
                let holdsFrom = fromHolders.contains(index), holdsTo = toHolders.contains(index)
                if holdsFrom && holdsTo {
                    if let point = points.first(where: { !frame.insetBy(dx: 1, dy: 1).contains($0) }) {
                        Issue.record("\(label): \(edge.part) leaves \(group.part) at \(point)",
                                     sourceLocation: sourceLocation)
                    }
                } else if !holdsFrom && !holdsTo {
                    if let point = points.first(where: frame.insetBy(dx: 1, dy: 1).contains) {
                        Issue.record("\(label): \(edge.part) enters \(group.part) at \(point)",
                                     sourceLocation: sourceLocation)
                    }
                } else {
                    // Which side of the frame each point is on, those on it
                    // left out.
                    let sides = points.compactMap { point -> Bool? in
                        if frame.insetBy(dx: 0.5, dy: 0.5).contains(point) { return true }
                        if !frame.insetBy(dx: -0.5, dy: -0.5).contains(point) { return false }
                        return nil
                    }
                    let crossings = zip(sides, sides.dropFirst()).filter { $0 != $1 }.count
                    #expect(crossings == 1 && sides.first == holdsFrom && sides.last == holdsTo,
                            "\(label): \(edge.part) crosses \(group.part) \(crossings) times",
                            sourceLocation: sourceLocation)
                }
                for plate in ownPlates {
                    if holdsFrom && holdsTo {
                        #expect(frame.insetBy(dx: 1, dy: 1).contains(plate),
                                "\(label): \(edge.part)'s text outside \(group.part)", sourceLocation: sourceLocation)
                    } else {
                        #expect(!frame.intersects(plate),
                                "\(label): \(edge.part)'s text inside \(group.part)", sourceLocation: sourceLocation)
                    }
                }
            }
            for title in Self.titles(graph, graphic) {
                if let point = points.first(where: title.rect.insetBy(dx: 1, dy: 1).contains) {
                    Issue.record("\(label): \(edge.part) runs under \(title.part)'s title at \(point)",
                                 sourceLocation: sourceLocation)
                }
            }
        }

        // Each group can be pointed at, by its title and along its frame;
        // its frame holds what it holds and nothing else, and no frame
        // overlaps another it doesn't hold or isn't held by.
        let groupTitles = Self.titles(graph, graphic)
        for (index, group) in graph.groups.enumerated() {
            guard let frame = frames[index] else {
                Issue.record("\(label): \(group.part) has no frame", sourceLocation: sourceLocation)
                continue
            }
            let drawnFrame = graphic.elements.contains { element in
                let rect: CGRect
                switch element {
                case .frame(let found) where !group.region: rect = found
                case .region(let found) where group.region: rect = found
                default: return false
                }
                return abs(rect.minX - frame.minX) < 0.01 && abs(rect.minY - frame.minY) < 0.01
                    && abs(rect.maxX - frame.maxX) < 0.01 && abs(rect.maxY - frame.maxY) < 0.01
            }
            #expect(drawnFrame, "\(label): \(group.part) drawn", sourceLocation: sourceLocation)
            if !group.region {
                #expect(graphic.part(at: CGPoint(x: frame.minX, y: frame.minY)) == group.part,
                        "\(label): \(group.part) at its frame", sourceLocation: sourceLocation)
            }
            if !group.region, let title = groupTitles.first(where: { $0.part == group.part }) {
                #expect(frame.contains(title.rect), "\(label): \(group.part)'s title outside", sourceLocation: sourceLocation)
                #expect(graphic.part(at: CGPoint(x: title.rect.midX, y: title.rect.midY)) == group.part,
                        "\(label): \(group.part) at its title", sourceLocation: sourceLocation)
                for (part, box) in boxes where box.intersects(title.rect) {
                    Issue.record("\(label): \(part) over \(group.part)'s title", sourceLocation: sourceLocation)
                }
                for plate in plates where plate.intersects(title.rect) {
                    Issue.record("\(label): \(plate) over \(group.part)'s title", sourceLocation: sourceLocation)
                }
            }
            for (node, drawn) in graph.nodes.enumerated() {
                guard let box = boxes[drawn.part] else { continue }
                if holders(graph, node).contains(index) {
                    #expect(frame.insetBy(dx: 4, dy: 4).contains(box), "\(label): \(drawn.part) not inside \(group.part)",
                            sourceLocation: sourceLocation)
                } else {
                    #expect(!frame.intersects(box), "\(label): \(drawn.part) inside \(group.part)",
                            sourceLocation: sourceLocation)
                }
            }
            for (other, otherFrame) in frames.enumerated() where other != index {
                guard let otherFrame else { continue }
                let nested = holders(graph, graph.nodes.count + other).contains(index)
                    || holders(graph, graph.nodes.count + index).contains(other)
                if holders(graph, graph.nodes.count + other).contains(index) {
                    #expect(frame.insetBy(dx: 4, dy: 4).contains(otherFrame),
                            "\(label): \(graph.groups[other].part) not inside \(group.part)", sourceLocation: sourceLocation)
                } else if !nested {
                    #expect(!frame.intersects(otherFrame),
                            "\(label): \(graph.groups[other].part) overlaps \(group.part)", sourceLocation: sourceLocation)
                }
            }
        }

        // Each note sits beside its node, across the flow, in the frames
        // holding its node and no others, joined to its node's outline by a
        // dotted line, and over nothing else drawn.
        for note in graph.notes {
            guard let box = noteBoxes[note.part] else {
                Issue.record("\(label): \(note.part) has no box", sourceLocation: sourceLocation)
                continue
            }
            #expect(graphic.part(at: CGPoint(x: box.midX, y: box.midY)) == note.part,
                    "\(label): \(note.part) at its center", sourceLocation: sourceLocation)
            if let line = edges.first(where: { $0.part == note.part }), outlines.indices.contains(note.node) {
                let points = Array(line.points(steps: 24).dropFirst().dropLast())
                for other in edges where other.part != note.part {
                    let path = other.points(steps: 24)
                    if let point = points.first(where: { MermaidGraphic.distance(from: $0, to: path) < 1.5 }) {
                        Issue.record("\(label): \(note.part)'s line meets \(other.part) at \(point)",
                                     sourceLocation: sourceLocation)
                    }
                }
                #expect(line.stroke == .dotted && line.ending == .none, "\(label): \(note.part)'s line",
                        sourceLocation: sourceLocation)
                #expect(outlines[note.node].isOn(line.start),
                        "\(label): \(note.part)'s line starts off its node at \(line.start)", sourceLocation: sourceLocation)
                let tip = line.head.tip
                let touches = box.insetBy(dx: -1.5, dy: -1.5).contains(tip) && !box.insetBy(dx: 1.5, dy: 1.5).contains(tip)
                #expect(touches, "\(label): \(note.part)'s line ends at \(tip), not on \(box)", sourceLocation: sourceLocation)
            } else {
                Issue.record("\(label): \(note.part) has no line", sourceLocation: sourceLocation)
            }
            for (index, frame) in frames.enumerated() {
                guard let frame else { continue }
                if holders(graph, note.node).contains(index) {
                    #expect(frame.insetBy(dx: 4, dy: 4).contains(box), "\(label): \(note.part) not inside \(graph.groups[index].part)",
                            sourceLocation: sourceLocation)
                } else {
                    #expect(!frame.intersects(box), "\(label): \(note.part) inside \(graph.groups[index].part)",
                            sourceLocation: sourceLocation)
                }
            }
            for (part, other) in boxes where other.insetBy(dx: -4, dy: -4).intersects(box) {
                Issue.record("\(label): \(note.part) over \(part)", sourceLocation: sourceLocation)
            }
            for plate in plates where plate.intersects(box) {
                Issue.record("\(label): \(note.part) under \(plate)", sourceLocation: sourceLocation)
            }
            for (part, other) in noteBoxes where part != note.part && other.intersects(box) {
                Issue.record("\(label): \(note.part) over \(part)", sourceLocation: sourceLocation)
            }
            for title in Self.titles(graph, graphic) where title.rect.intersects(box) {
                Issue.record("\(label): \(note.part) over \(title.part)'s title", sourceLocation: sourceLocation)
            }
        }

        // No node or edge text is drawn over another.
        let shapes = Array(boxes.values)
        for (i, a) in shapes.enumerated() {
            for b in shapes[(i + 1)...] {
                #expect(!a.insetBy(dx: -4, dy: -4).intersects(b), "\(label): \(a) and \(b)", sourceLocation: sourceLocation)
            }
            for plate in plates {
                #expect(!a.intersects(plate), "\(label): \(a) under \(plate)", sourceLocation: sourceLocation)
            }
        }
        for (i, a) in plates.enumerated() {
            for b in plates[(i + 1)...] {
                #expect(!a.intersects(b), "\(label): plates \(a) and \(b)", sourceLocation: sourceLocation)
            }
        }

        // Everything drawn is inside the drawing, a margin from its edge,
        // and the drawing is one both apps can show whole.
        let inside = CGRect(origin: .zero, size: graphic.size).insetBy(dx: LayeredGraphic.margin - 1.5,
                                                                      dy: LayeredGraphic.margin - 1.5)
        for edge in edges {
            #expect(inside.contains(edge.bounds), "\(label): \(edge.part) \(edge.bounds) outside \(graphic.size)",
                    sourceLocation: sourceLocation)
            #expect(inside.contains(edge.head.tip), "\(label): \(edge.part)'s head outside \(graphic.size)",
                    sourceLocation: sourceLocation)
        }
        for element in graphic.elements {
            if case .edge = element { continue }
            let rect = element.extent
            if rect.isNull { continue }
            #expect(inside.contains(rect), "\(label): \(element) outside \(graphic.size)", sourceLocation: sourceLocation)
        }
        #expect(graphic.size.width <= LayeredGraphic.maxSide && graphic.size.height <= LayeredGraphic.maxSide
            && graphic.size.width * graphic.size.height <= LayeredGraphic.maxArea,
                "\(label): \(graphic.size) too large", sourceLocation: sourceLocation)

        // Every word written is drawn, wrapped rather than cut.
        func written(_ lines: [[String]]) -> [String] {
            lines.flatMap { $0.flatMap { $0.split(separator: " ").map(String.init) } }.sorted()
        }
        #expect(words(graphic, .node).sorted() == written(graph.nodes.map { $0.lines + $0.sections.flatMap { $0 } }),
                "\(label): node text", sourceLocation: sourceLocation)
        #expect(words(graphic, .label).sorted() == written(graph.edges.map { $0.lines + [$0.fromCount, $0.toCount] }),
                "\(label): edge text", sourceLocation: sourceLocation)
        let title = graph.title.split(separator: " ").map(String.init)
        #expect(words(graphic, .title) == title, "\(label): title", sourceLocation: sourceLocation)
        #expect(words(graphic, .group).sorted() == written(graph.groups.map(\.lines)),
                "\(label): group titles", sourceLocation: sourceLocation)
        #expect(words(graphic, .note).sorted() == written(graph.notes.map(\.lines)),
                "\(label): note text", sourceLocation: sourceLocation)
    }

    /// Where each note is drawn, from the box its part is pointed at by.
    static func notes(_ graph: LayeredGraphic.Graph, _ graphic: MermaidGraphic) -> [Part: CGRect] {
        let parts = Set(graph.notes.map(\.part))
        var result: [Part: CGRect] = [:]
        for hit in graphic.hits {
            if parts.contains(hit.part), case .box(let rect) = hit.shape { result[hit.part] = rect }
        }
        return result
    }

    /// Where each group's title is drawn, from the box its part is pointed
    /// at by.
    static func titles(_ graph: LayeredGraphic.Graph, _ graphic: MermaidGraphic) -> [(part: Part, rect: CGRect)] {
        let parts = Set(graph.groups.map(\.part))
        return graphic.hits.compactMap { hit in
            guard parts.contains(hit.part), case .box(let rect) = hit.shape else { return nil }
            return (hit.part, rect)
        }
    }

    /// Lays graph out every way the apps can, flowing each of directions:
    /// as it is, and compact flowing down or up, as a narrow column lays it
    /// out. Checks each layout.
    static func expectEveryLayoutReadable(_ graph: LayeredGraphic.Graph, fonts: MermaidGraphic.Fonts, _ name: String,
                                          directions: [LayeredGraphic.Direction] = [.down, .up, .right, .left],
                                          sourceLocation: SourceLocation = #_sourceLocation) throws {
        for direction in directions {
            for compact in direction.sideways ? [false] : [false, true] {
                let graphic = try LayeredGraphic.make(graph, fonts: fonts, direction: direction, compact: compact,
                                                      budget: LayoutBudget(.seconds(5)))
                expectReadable(graph, graphic, "\(name) \(direction)\(compact ? " compact" : "")",
                               sourceLocation: sourceLocation)
            }
        }
    }
}
