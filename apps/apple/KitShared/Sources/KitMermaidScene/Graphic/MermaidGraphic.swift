import CoreGraphics
import CoreText
import Foundation
import KitMermaid

/// A Mermaid diagram laid out for a graphical client rather than a
/// terminal's cells (ADR 0092): shapes, curves and lines of text in points,
/// in drawing order, and where each part a person can point at is drawn.
/// It is theme independent: elements name inks and text roles that each app
/// resolves.
public struct MermaidGraphic: Equatable, Sendable {
    /// What an element is colored as, resolved against the theme when drawn.
    public enum Ink: Hashable, CaseIterable, Sendable {
        /// Flowchart edges and sequence messages.
        case line
        /// Sequence lifelines and block dividers.
        case lifeline
        case nodeFill, nodeStroke
        case noteFill, noteStroke
        case blockStroke
        /// A block keyword's tag.
        case tagFill
        case text
        case secondary
        /// The card behind the diagram, to clear lines from behind text.
        case card
    }

    public enum TextRole: Equatable, Sendable {
        /// A state's or node's text.
        case node
        /// A transition's or edge's text, on its plate.
        case label
        case title
        /// A group's title, inside its frame.
        case group
        /// A note's text, inside it.
        case note
        /// A sequence message's text, above its line.
        case message
        /// A sequence block's keyword, in its tag, and a divider's.
        case keyword
        /// A sequence block's or a divider's condition.
        case condition
        /// A sequence message's number, on its badge.
        case number
    }

    /// The hues a sequence diagram's `rect` block is tinted with: the
    /// theme's accent hues, as Flexoki names them, each an angle of OKLCH
    /// hue. A color is tinted with the nearest.
    public enum Hue: CaseIterable, Equatable, Sendable {
        case red, orange, yellow, green, cyan, blue, purple, magenta

        /// The hue's OKLCH angle, in degrees: Flexoki's 400 shades'.
        public var angle: Double {
            switch self {
            case .red: 28
            case .orange: 49
            case .yellow: 87
            case .green: 119
            case .cyan: 187
            case .blue: 247
            case .purple: 291
            case .magenta: 350
            }
        }
    }

    /// One cubic Bézier piece of an edge, from the end of the one before.
    public struct Curve: Equatable, Sendable {
        public let control1: CGPoint
        public let control2: CGPoint
        public let end: CGPoint

        /// A straight piece from start to end.
        static func straight(from start: CGPoint, to end: CGPoint) -> Curve {
            Curve(control1: CGPoint(x: start.x + (end.x - start.x) / 3, y: start.y + (end.y - start.y) / 3),
                  control2: CGPoint(x: start.x + (end.x - start.x) * 2 / 3, y: start.y + (end.y - start.y) * 2 / 3),
                  end: end)
        }
    }

    /// How an edge's line is drawn.
    public enum Stroke: Equatable, Sendable { case solid, dotted, thick }

    /// A marker at either end of an edge.
    public enum Ending: Equatable, Sendable {
        case arrow, open, cross, circle, none
        case triangle, filledDiamond, hollowDiamond
        case cardinality(ERDiagram.Cardinality)
    }

    /// An edge: a run of curves from start, in its stroke, with its ending
    /// at the last curve's end and its beginning, as a message both ways
    /// has, at its start.
    public struct Edge: Equatable, Sendable {
        public let start: CGPoint
        public let curves: [Curve]
        public let part: Part
        public let stroke: Stroke
        public let ending: Ending
        public let beginning: Ending

        public init(start: CGPoint, curves: [Curve], part: Part, stroke: Stroke = .solid, ending: Ending = .arrow,
                    beginning: Ending = .none) {
            self.start = start
            self.curves = curves
            self.part = part
            self.stroke = stroke
            self.ending = ending
            self.beginning = beginning
        }

        /// A straight edge from start to end.
        public init(from start: CGPoint, to end: CGPoint, part: Part, stroke: Stroke = .solid, ending: Ending = .arrow,
                    beginning: Ending = .none) {
            self.init(start: start, curves: [Curve.straight(from: start, to: end)], part: part, stroke: stroke,
                      ending: ending, beginning: beginning)
        }

        /// Where the edge starts, and the way it leaves there, as a unit
        /// vector pointing back out of it, as `head` points.
        public var tail: (tip: CGPoint, direction: CGVector) {
            guard let first = curves.first else { return (start, CGVector(dx: 0, dy: -1)) }
            for to in [first.control1, first.control2, first.end] {
                let dx = start.x - to.x, dy = start.y - to.y
                let length = (dx * dx + dy * dy).squareRoot()
                if length > 0.01 { return (start, CGVector(dx: dx / length, dy: dy / length)) }
            }
            return (start, CGVector(dx: 0, dy: -1))
        }

        /// Where the edge ends, at its arrowhead's tip, and the way it points
        /// there, as a unit vector.
        public var head: (tip: CGPoint, direction: CGVector) {
            guard let last = curves.last else { return (start, CGVector(dx: 0, dy: 1)) }
            let before = curves.count > 1 ? curves[curves.count - 2].end : start
            for from in [last.control2, last.control1, before] {
                let dx = last.end.x - from.x, dy = last.end.y - from.y
                let length = (dx * dx + dy * dy).squareRoot()
                if length > 0.01 { return (last.end, CGVector(dx: dx / length, dy: dy / length)) }
            }
            return (last.end, CGVector(dx: 0, dy: 1))
        }

        /// The edge as a polyline, each curve cut into steps.
        public func points(steps: Int = 10) -> [CGPoint] {
            var points = [start]
            var from = start
            for curve in curves {
                for step in 1...steps {
                    let t = CGFloat(step) / CGFloat(steps), u = 1 - t
                    let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                    points.append(CGPoint(x: a * from.x + b * curve.control1.x + c * curve.control2.x + d * curve.end.x,
                                          y: a * from.y + b * curve.control1.y + c * curve.control2.y + d * curve.end.y))
                }
                from = curve.end
            }
            return points
        }

        /// The smallest rectangle holding the whole line, found from each
        /// curve's ends and the turning points between them, so a curve
        /// however long never reaches past it.
        public var bounds: CGRect {
            var minX = start.x, maxX = start.x, minY = start.y, maxY = start.y
            var from = start
            for curve in curves {
                for x in Self.extremes(from.x, curve.control1.x, curve.control2.x, curve.end.x) {
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                }
                for y in Self.extremes(from.y, curve.control1.y, curve.control2.y, curve.end.y) {
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                }
                from = curve.end
            }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        /// The values a cubic Bézier coordinate takes at its end and where
        /// its derivative is zero inside the curve.
        static func extremes(_ p0: CGFloat, _ p1: CGFloat, _ p2: CGFloat, _ p3: CGFloat) -> [CGFloat] {
            // B'(t) / 3 = a t² + b t + c
            let a = -p0 + 3 * p1 - 3 * p2 + p3, b = 2 * (p0 - 2 * p1 + p2), c = p1 - p0
            var roots: [CGFloat] = []
            if abs(a) < 1e-9 {
                if abs(b) > 1e-9 { roots.append(-c / b) }
            } else {
                let discriminant = b * b - 4 * a * c
                if discriminant >= 0 {
                    let root = discriminant.squareRoot()
                    roots += [(-b + root) / (2 * a), (-b - root) / (2 * a)]
                }
            }
            var values = [p0, p3]
            for t in roots where t > 0 && t < 1 {
                let u = 1 - t
                values.append(u * u * u * p0 + 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t * p3)
            }
            return values
        }
    }

    /// How a node is drawn within its rectangle.
    public enum NodeShape: Equatable, Sendable {
        /// A rectangle with rounded corners, lifted from the card.
        case box(radius: CGFloat)
        /// A rectangle whose short sides are half circles.
        case stadium
        /// A circle filling a square.
        case circle
        /// A cylinder standing upright, its top and bottom curving `depth`
        /// past where its sides end, as half ellipses.
        case cylinder(depth: CGFloat)
        /// A rhombus with its corners at the middle of each side.
        case diamond
        /// A filled dot, as a state diagram's start.
        case dot
        /// A ring around a dot, as a state diagram's end.
        case ring
        /// A filled bar across the flow, as a state diagram's fork or join.
        case bar
        /// A stick figure filling the rectangle, as a sequence diagram's
        /// actor.
        case actor
    }

    public enum Element: Equatable, Sendable {
        /// A group's frame, drawn behind what it holds.
        case frame(CGRect)
        /// A concurrent region's dashed frame, inside its state's.
        case region(CGRect)
        /// An edge's line, then its arrowhead.
        case edge(Edge)
        /// The plate an edge's text sits on, in the card's color.
        case plate(CGRect)
        /// A node in its shape, filling the rectangle.
        case node(NodeShape, CGRect)
        /// A note beside a node, in the note's colors.
        case note(CGRect)
        /// A line of text centered on a point.
        case text(String, at: CGPoint, TextRole)
        /// A sequence participant's lifeline, or a piece of one, from one
        /// point straight to another.
        case lifeline(CGPoint, CGPoint)
        /// A sequence `rect` block: a band tinted with a hue, or with the
        /// theme's neutral color, under what it holds, and how many bands
        /// it is inside, each tinting it a little more.
        case band(CGRect, Hue?, depth: Int)
        /// A pie slice, measured clockwise from twelve o'clock.
        case sector(center: CGPoint, radius: CGFloat, start: CGFloat, end: CGFloat, hue: Hue)
        /// A pie legend's categorical color chip.
        case swatch(CGRect, Hue)
        /// A sequence block's keyword's tag, at its frame's corner.
        case tag(CGRect)
        /// A dashed line dividing a sequence block, from one point straight
        /// to another.
        case divider(CGPoint, CGPoint)
        /// A solid line between two compartments of a class box.
        case rule(CGPoint, CGPoint)
        /// The badge a sequence message's number sits on.
        case badge(CGRect)
        /// A sequence participant's activation, a narrow bar on its
        /// lifeline.
        case activation(CGRect)
    }

    /// Where a part is drawn, for pointing at it.
    public enum Shape: Equatable, Sendable {
        case box(CGRect)
        case line([CGPoint])
        case sector(center: CGPoint, radius: CGFloat, start: CGFloat, end: CGFloat)
    }

    public struct Hit: Equatable, Sendable {
        public let part: Part
        public let shape: Shape

        func moved(by offset: CGVector) -> Hit {
            switch shape {
            case .box(let rect): Hit(part: part, shape: .box(rect.offsetBy(dx: offset.dx, dy: offset.dy)))
            case .line(let points): Hit(part: part, shape: .line(points.map { $0.moved(by: offset) }))
            case .sector(let center, let radius, let start, let end):
                Hit(part: part, shape: .sector(center: center.moved(by: offset), radius: radius, start: start, end: end))
            }
        }
    }

    public let size: CGSize
    public let elements: [Element]
    public let hits: [Hit]
    /// What the diagram is, for VoiceOver: its kind, size and title.
    public let summary: String

    /// How far from a line a point still points at it, in points.
    public static let lineReach: CGFloat = 6
    /// The length and width of an arrowhead.
    public static let headLength: CGFloat = 8
    public static let headWidth: CGFloat = 7
    /// The length and width of the UML relationship markers.
    static let triangleLength: CGFloat = 11
    static let diamondLength: CGFloat = 14
    static let relationMarkerWidth: CGFloat = 10
    /// The radius of a cross or a circle ending an edge.
    public static let endingRadius: CGFloat = 4

    /// The part drawn under a point: the smallest box over it, or else the
    /// one part whose line runs nearest it within reach. Where two parts'
    /// lines run as near, it points at neither.
    public func part(at point: CGPoint) -> Part? {
        var found: Part?
        var area = CGFloat.infinity
        for hit in hits {
            guard case .box(let rect) = hit.shape, rect.contains(point) else { continue }
            if rect.width * rect.height < area {
                found = hit.part
                area = rect.width * rect.height
            }
        }
        if let found { return found }
        for hit in hits {
            guard case .sector(let center, let radius, let start, let end) = hit.shape else { continue }
            let dx = point.x - center.x, dy = point.y - center.y
            if dx * dx + dy * dy > radius * radius { continue }
            let angle = atan2(dx, -dy)
            let clockwise = angle < 0 ? angle + 2 * .pi : angle
            if clockwise >= start && clockwise < end { return hit.part }
        }
        var nearest = Self.lineReach
        var tie = false
        for hit in hits {
            guard case .line(let points) = hit.shape else { continue }
            let distance = Self.distance(from: point, to: points)
            guard distance <= Self.lineReach else { continue }
            if distance <= nearest - 0.5 || found == nil && distance <= nearest {
                tie = false
                nearest = distance
                found = hit.part
            } else if distance < nearest + 0.5, found != hit.part {
                tie = true
            }
        }
        return tie ? nil : found
    }

    /// Where a part is drawn, as both apps highlight it.
    public func highlight(_ part: Part) -> MermaidHighlight {
        var boxes: [CGRect] = []
        var lines: [MermaidHighlight.Segment] = []
        var bounds = CGRect.null
        for hit in hits where hit.part == part {
            switch hit.shape {
            case .box(let rect):
                let grown = rect.insetBy(dx: -MermaidHighlight.outset, dy: -MermaidHighlight.outset)
                boxes.append(grown)
                bounds = bounds.union(grown)
            case .sector(let center, let radius, let start, let end):
                let steps = max(1, Int(ceil((end - start) / (.pi / 24))))
                let arc = (0...steps).map { index in
                    let angle = start + (end - start) * CGFloat(index) / CGFloat(steps)
                    return CGPoint(x: center.x + sin(angle) * radius, y: center.y - cos(angle) * radius)
                }
                let points = end - start >= 2 * .pi ? arc : [center] + arc + [center]
                for (from, to) in zip(points, points.dropFirst()) {
                    lines.append(MermaidHighlight.Segment(from: from, to: to))
                    bounds = bounds.union(CGRect(x: min(from.x, to.x), y: min(from.y, to.y),
                                                 width: abs(to.x - from.x), height: abs(to.y - from.y)))
                }
            case .line(let points):
                for (from, to) in zip(points, points.dropFirst()) {
                    lines.append(MermaidHighlight.Segment(from: from, to: to))
                    bounds = bounds.union(CGRect(x: min(from.x, to.x), y: min(from.y, to.y),
                                                 width: abs(to.x - from.x), height: abs(to.y - from.y)))
                }
            }
        }
        return MermaidHighlight(boxes: boxes, lines: lines, bounds: bounds.isNull ? .zero : bounds)
    }

    /// The parts drawn, each once, in drawing order.
    public var parts: [Part] {
        var seen = Set<Part>()
        return hits.compactMap { seen.insert($0.part).inserted ? $0.part : nil }
    }

    static func length(_ dx: CGFloat, _ dy: CGFloat) -> CGFloat { (dx * dx + dy * dy).squareRoot() }

    static func distance(from point: CGPoint, to points: [CGPoint]) -> CGFloat {
        guard var previous = points.first else { return .infinity }
        var best = length(point.x - previous.x, point.y - previous.y)
        for next in points.dropFirst() {
            let dx = next.x - previous.x, dy = next.y - previous.y
            let squared = dx * dx + dy * dy
            let t = squared > 0 ? max(0, min(1, ((point.x - previous.x) * dx + (point.y - previous.y) * dy) / squared)) : 0
            best = min(best, length(point.x - (previous.x + t * dx), point.y - (previous.y + t * dy)))
            previous = next
        }
        return best
    }
}

extension MermaidGraphic {
    /// The fonts a graphic is laid out in, and drawn in by the app, so its
    /// text fits where layout measured it.
    public struct Fonts: Equatable, @unchecked Sendable {
        // CTFont is immutable and safe to share between threads.
        public let node: CTFont
        public let label: CTFont
        public let title: CTFont

        public init(node: CTFont, label: CTFont, title: CTFont) {
            self.node = node
            self.label = label
            self.title = title
        }

        /// The system's interface font: node text at size, edge text a point
        /// smaller, the title a point larger and semibold.
        public static func system(size: CGFloat) -> Fonts {
            func font(_ type: CTFontUIFontType, _ size: CGFloat) -> CTFont {
                CTFontCreateUIFontForLanguage(type, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            }
            return Fonts(node: font(.system, size), label: font(.system, size - 1), title: font(.emphasizedSystem, size + 1))
        }

        /// What tells two sets of fonts apart, for caching layouts.
        public var key: String {
            [node, label, title].map { "\(CTFontCopyPostScriptName($0) as String)@\(CTFontGetSize($0))" }
                .joined(separator: ",")
        }

        public static func == (lhs: Fonts, rhs: Fonts) -> Bool { lhs.key == rhs.key }

        func font(_ role: TextRole) -> CTFont {
            switch role {
            case .node: node
            case .label: label
            case .title: title
            case .group: node
            case .note, .message, .condition: label
            case .keyword: CTFontCreateCopyWithSymbolicTraits(label, 0, nil, .traitBold, .traitBold) ?? label
            case .number:
                CTFontCreateCopyWithSymbolicTraits(label, CTFontGetSize(label) - 2, nil, .traitBold, .traitBold)
                    ?? CTFontCreateCopyWithAttributes(label, CTFontGetSize(label) - 2, nil, nil)
            }
        }
    }
}

/// Text measured with CoreText, which is safe off the main thread.
enum GraphicText {
    struct Line {
        let text: String
        let width: CGFloat
    }

    static func width(_ text: String, _ font: CTFont) -> CGFloat {
        let attributed = NSAttributedString(string: text,
                                            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)).rounded(.up)
    }

    /// The height of one line of text.
    static func lineHeight(_ font: CTFont) -> CGFloat {
        (CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)).rounded(.up)
    }

    /// lines, each wrapped at spaces to fit limit; a word wider than limit
    /// keeps a line of its own.
    static func wrap(_ lines: [String], _ font: CTFont, limit: CGFloat) -> [Line] {
        var result: [Line] = []
        let space = width(" ", font)
        for line in lines {
            var current = ""
            var used: CGFloat = 0
            for word in line.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
                let wide = width(word, font)
                if current.isEmpty {
                    current = word
                    used = wide
                } else if used + space + wide <= limit {
                    current += " " + word
                    used += space + wide
                } else {
                    result.append(Line(text: current, width: used))
                    current = word
                    used = wide
                }
            }
            if !current.isEmpty { result.append(Line(text: current, width: used)) }
        }
        return result
    }
}

extension MermaidGraphic.Element {
    /// The area the element covers, beyond its line's width, or null for
    /// text, which sits on a node, a plate, or the title's row.
    var extent: CGRect {
        switch self {
        case .edge(let edge):
            let reach = MermaidGraphic.headLength
            let tip = edge.head.tip
            return edge.bounds.union(CGRect(x: tip.x - reach, y: tip.y - reach, width: reach * 2, height: reach * 2))
                .insetBy(dx: -1, dy: -1)
        case .plate(let rect), .node(_, let rect), .frame(let rect), .note(let rect), .region(let rect),
             .band(let rect, _, _), .swatch(let rect, _), .tag(let rect), .badge(let rect), .activation(let rect): return rect
        case .sector(let center, let radius, _, _, _):
            return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        case .lifeline(let from, let to), .divider(let from, let to), .rule(let from, let to):
            return CGRect(x: min(from.x, to.x), y: min(from.y, to.y), width: abs(to.x - from.x), height: abs(to.y - from.y))
        case .text: return .null
        }
    }

    func moved(by offset: CGVector) -> Self {
        if offset.dx == 0 && offset.dy == 0 { return self }
        return switch self {
        case .edge(let edge):
            .edge(MermaidGraphic.Edge(start: edge.start.moved(by: offset), curves: edge.curves.map {
                MermaidGraphic.Curve(control1: $0.control1.moved(by: offset), control2: $0.control2.moved(by: offset),
                                     end: $0.end.moved(by: offset))
            }, part: edge.part, stroke: edge.stroke, ending: edge.ending, beginning: edge.beginning))
        case .plate(let rect): .plate(rect.offsetBy(dx: offset.dx, dy: offset.dy))
        case .frame(let rect): .frame(rect.offsetBy(dx: offset.dx, dy: offset.dy))
        case .region(let rect): .region(rect.offsetBy(dx: offset.dx, dy: offset.dy))
        case .note(let rect): .note(rect.offsetBy(dx: offset.dx, dy: offset.dy))
        case .node(let shape, let rect): .node(shape, rect.offsetBy(dx: offset.dx, dy: offset.dy))
        case .text(let text, let point, let role): .text(text, at: point.moved(by: offset), role)
        case .lifeline(let from, let to): .lifeline(from.moved(by: offset), to.moved(by: offset))
        case .band(let rect, let hue, let depth): .band(rect.offsetBy(dx: offset.dx, dy: offset.dy), hue, depth: depth)
        case .sector(let center, let radius, let start, let end, let hue):
            .sector(center: center.moved(by: offset), radius: radius, start: start, end: end, hue: hue)
        case .swatch(let rect, let hue): .swatch(rect.offsetBy(dx: offset.dx, dy: offset.dy), hue)
        case .tag(let rect): .tag(rect.offsetBy(dx: offset.dx, dy: offset.dy))
        case .divider(let from, let to): .divider(from.moved(by: offset), to.moved(by: offset))
        case .rule(let from, let to): .rule(from.moved(by: offset), to.moved(by: offset))
        case .badge(let rect): .badge(rect.offsetBy(dx: offset.dx, dy: offset.dy))
        case .activation(let rect): .activation(rect.offsetBy(dx: offset.dx, dy: offset.dy))
        }
    }
}

extension CGPoint {
    func moved(by offset: CGVector) -> CGPoint { CGPoint(x: x + offset.dx, y: y + offset.dy) }
}
