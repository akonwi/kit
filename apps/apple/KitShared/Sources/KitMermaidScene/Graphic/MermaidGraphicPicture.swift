import KitMermaid
import SwiftUI

/// A graphic drawn in the app's colors (ADR 0092), as both apps show it in
/// a transcript card, on its own, and in exported images. Its text is set
/// in the fonts it was laid out in, so it fits where layout measured it.
/// A tall graphic is drawn in bands, each within the largest texture a GPU
/// can show.
public struct MermaidGraphicPicture: View {
    let graphic: MermaidGraphic
    let fonts: MermaidGraphic.Fonts
    let colors: [MermaidGraphic.Ink: Color]
    let dark: Bool

    /// colors maps each ink to the theme's color for it; dark deepens the
    /// shadow that lifts states from the card.
    public init(graphic: MermaidGraphic, fonts: MermaidGraphic.Fonts, colors: [MermaidGraphic.Ink: Color], dark: Bool) {
        self.graphic = graphic
        self.fonts = fonts
        self.colors = colors
        self.dark = dark
    }

    /// The tallest band, in points.
    static let bandLimit: CGFloat = 1024

    public var body: some View {
        let size = graphic.size
        let count = max(1, Int((size.height / Self.bandLimit).rounded(.up)))
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { band in
                let top = CGFloat(band) * Self.bandLimit
                Canvas { context, _ in
                    context.translateBy(x: 0, y: -top)
                    Self.draw(graphic, in: &context, fonts: fonts, colors: colors, dark: dark)
                }
                .frame(width: size.width, height: max(0, min(Self.bandLimit, size.height - top)))
            }
        }
        .frame(width: size.width, height: size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(graphic.summary)
    }

    static func draw(_ graphic: MermaidGraphic, in context: inout GraphicsContext, fonts: MermaidGraphic.Fonts,
                     colors: [MermaidGraphic.Ink: Color], dark: Bool) {
        func ink(_ value: MermaidGraphic.Ink) -> Color { colors[value, default: .primary] }
        /// A node's outline, filled and lifted from the card.
        func lifted(_ shape: Path) {
            context.drawLayer { layer in
                layer.addFilter(.shadow(color: .black.opacity(dark ? 0.35 : 0.07), radius: 2, y: 1))
                layer.fill(shape, with: .color(ink(.nodeFill)))
            }
            context.stroke(shape, with: .color(ink(.nodeStroke)), lineWidth: 1)
        }
        for element in graphic.elements {
            switch element {
            case .edge(let edge):
                context.stroke(path(edge), with: .color(ink(.line)), style: style(edge.stroke))
                for (ending, end) in [(edge.ending, edge.head), (edge.beginning, edge.tail)] {
                    switch ending {
                    case .arrow: context.fill(head(end), with: .color(ink(.line)))
                    case .open: context.stroke(openHead(end), with: .color(ink(.line)), style: style(.solid))
                    case .cross: context.stroke(cross(end), with: .color(ink(.line)), style: style(.solid))
                    case .circle: context.fill(Path(ellipseIn: endCircle(end)), with: .color(ink(.line)))
                    case .triangle, .hollowDiamond:
                        let marker = relationMarker(ending, end)
                        context.fill(marker, with: .color(ink(.card)))
                        context.stroke(marker, with: .color(ink(.line)), style: style(.solid))
                    case .filledDiamond: context.fill(relationMarker(ending, end), with: .color(ink(.line)))
                    case .cardinality(let value):
                        let marker = cardinalityMarker(value, end)
                        context.stroke(marker.lines, with: .color(ink(.line)), style: style(.solid))
                        if let ring = marker.ring {
                            let outline = Path(ellipseIn: ring)
                            context.fill(outline, with: .color(ink(.card)))
                            context.stroke(outline, with: .color(ink(.line)), style: style(.solid))
                        }
                    case .none: break
                    }
                }
            case .lifeline(let from, let to):
                var line = Path()
                line.move(to: from)
                line.addLine(to: to)
                context.stroke(line, with: .color(ink(.lifeline)), lineWidth: 1)
            case .rule(let from, let to):
                var path = Path()
                path.move(to: from)
                path.addLine(to: to)
                context.stroke(path, with: .color(ink(.nodeStroke)), lineWidth: 1)
            case .divider(let from, let to):
                var line = Path()
                line.move(to: from)
                line.addLine(to: to)
                context.stroke(line, with: .color(ink(.blockStroke)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            case .band(let rect, let hue, let depth):
                context.fill(Path(roundedRect: rect, cornerRadius: LayeredGraphic.frameRadius, style: .continuous),
                             with: .color(bandColor(hue, depth: depth, dark: dark, card: ink(.card), neutral: ink(.secondary))))
            case .sector(let center, let radius, let start, let end, let hue):
                var sector = Path()
                if end - start >= 2 * .pi {
                    sector.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                                 width: radius * 2, height: radius * 2))
                } else {
                    sector.move(to: center)
                    sector.addArc(center: center, radius: radius, startAngle: .radians(Double(start - .pi / 2)),
                                  endAngle: .radians(Double(end - .pi / 2)), clockwise: false)
                    sector.closeSubpath()
                }
                context.fill(sector, with: .color(categoricalColor(hue, dark: dark)))
                context.stroke(sector, with: .color(ink(.card)), lineWidth: 1)
            case .swatch(let rect, let hue):
                context.fill(Path(roundedRect: rect, cornerRadius: 3, style: .continuous),
                             with: .color(categoricalColor(hue, dark: dark)))
            case .tag(let rect):
                let shape = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: SequenceGraphic.tagRadius,
                                 style: .continuous)
                context.fill(shape, with: .color(ink(.tagFill)))
                context.stroke(shape, with: .color(ink(.blockStroke)), lineWidth: 1)
            case .activation(let rect):
                let shape = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0), cornerRadius: 2, style: .continuous)
                context.fill(shape, with: .color(ink(.nodeFill)))
                context.stroke(shape, with: .color(ink(.nodeStroke)), lineWidth: 1)
            case .badge(let rect):
                context.fill(Path(roundedRect: rect, cornerRadius: rect.height / 2, style: .continuous),
                             with: .color(ink(.line)))
            case .node(.actor, let rect):
                context.stroke(actor(rect), with: .color(ink(.nodeStroke)),
                               style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
            case .plate(let rect):
                context.fill(Path(roundedRect: rect, cornerRadius: 4, style: .continuous), with: .color(ink(.card)))
            case .region(let rect):
                context.stroke(Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: LayeredGraphic.frameRadius,
                                    style: .continuous), with: .color(ink(.blockStroke)),
                               style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            case .note(let rect):
                let shape = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4, style: .continuous)
                context.fill(shape, with: .color(ink(.noteFill)))
                context.stroke(shape, with: .color(ink(.noteStroke)), lineWidth: 1)
            case .frame(let rect):
                context.stroke(Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: LayeredGraphic.frameRadius,
                                    style: .continuous), with: .color(ink(.blockStroke)), lineWidth: 1)
            case .node(.box(let radius), let rect):
                lifted(Path(roundedRect: rect, cornerRadius: radius, style: .continuous))
            case .node(.stadium, let rect):
                lifted(Path(roundedRect: rect, cornerRadius: rect.height / 2, style: .circular))
            case .node(.circle, let rect):
                lifted(Path(ellipseIn: rect))
            case .node(.diamond, let rect):
                var shape = Path()
                shape.move(to: CGPoint(x: rect.midX, y: rect.minY))
                shape.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                shape.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
                shape.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
                shape.closeSubpath()
                lifted(shape)
            case .node(.cylinder(let depth), let rect):
                lifted(cylinder(rect, depth: depth))
                // The near rim of its top: increasing angles, from the right
                // through the bottom.
                var rim = Path()
                rim.addArc(center: .zero, radius: 1, startAngle: .zero, endAngle: .degrees(180), clockwise: false,
                           transform: CGAffineTransform(translationX: rect.midX, y: rect.minY + depth)
                               .scaledBy(x: rect.width / 2, y: depth))
                context.stroke(rim, with: .color(ink(.nodeStroke)), lineWidth: 1)
            case .node(.bar, let rect):
                context.fill(Path(roundedRect: rect, cornerRadius: min(rect.width, rect.height) / 2, style: .continuous),
                             with: .color(ink(.text)))
            case .node(.dot, let rect):
                context.fill(Path(ellipseIn: rect), with: .color(ink(.text)))
            case .node(.ring, let rect):
                let center = CGPoint(x: rect.midX, y: rect.midY), radius = rect.width / 2
                context.fill(Path(ellipseIn: rect), with: .color(ink(.card)))
                context.stroke(Path(ellipseIn: circle(center, radius - 0.75)), with: .color(ink(.text)), lineWidth: 1.5)
                context.fill(Path(ellipseIn: circle(center, radius * 0.55)), with: .color(ink(.text)))
            case .text(let text, let point, let role):
                let color = switch role {
                case .label, .group, .keyword, .condition: ink(.secondary)
                case .number: ink(.card)
                case .node, .title, .note, .message: ink(.text)
                }
                let resolved = context.resolve(Text(text).font(Font(fonts.font(role))).foregroundColor(color))
                context.draw(resolved, at: point, anchor: .center)
            }
        }
    }

    private static func circle(_ center: CGPoint, _ radius: CGFloat) -> CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    /// How an edge's line is stroked.
    static func style(_ stroke: MermaidGraphic.Stroke) -> StrokeStyle {
        switch stroke {
        case .solid: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round)
        case .thick: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
        case .dotted: StrokeStyle(lineWidth: 1.25, lineCap: .butt, lineJoin: .round, dash: [3, 3])
        }
    }

    /// How far back from its tip an edge's line stops inside an ending:
    /// where an arrowhead begins to narrow, at a cross's middle, or at a
    /// circle's middle. An open arrowhead is only lines, so the line runs
    /// to its tip.
    static func back(_ ending: MermaidGraphic.Ending) -> CGFloat {
        switch ending {
        case .arrow: MermaidGraphic.headLength * 0.6
        case .cross, .circle: MermaidGraphic.endingRadius
        case .triangle: MermaidGraphic.triangleLength
        case .filledDiamond, .hollowDiamond: MermaidGraphic.diamondLength
        case .cardinality, .open, .none: 0
        }
    }

    /// An edge's line, stopping inside its ending and its beginning.
    static func path(_ edge: MermaidGraphic.Edge) -> Path {
        let back = back(edge.ending)
        var path = Path()
        let tail = edge.tail, front = Self.back(edge.beginning)
        path.move(to: CGPoint(x: tail.tip.x - tail.direction.dx * front, y: tail.tip.y - tail.direction.dy * front))
        for (index, curve) in edge.curves.enumerated() {
            var end = curve.end
            if index == edge.curves.count - 1 && back > 0 {
                let head = edge.head
                end = CGPoint(x: head.tip.x - head.direction.dx * back, y: head.tip.y - head.direction.dy * back)
            }
            path.addCurve(to: end, control1: curve.control1, control2: curve.control2)
        }
        return path
    }

    /// A cross ending: an X centered its radius back from the tip.
    static func cross(_ end: (tip: CGPoint, direction: CGVector)) -> Path {
        let (tip, direction) = end
        let radius = MermaidGraphic.endingRadius
        let center = CGPoint(x: tip.x - direction.dx * radius, y: tip.y - direction.dy * radius)
        // The arms run at 45° to the line.
        let a = CGVector(dx: (direction.dx - direction.dy) * radius * 0.7071,
                         dy: (direction.dy + direction.dx) * radius * 0.7071)
        let b = CGVector(dx: (direction.dx + direction.dy) * radius * 0.7071,
                         dy: (direction.dy - direction.dx) * radius * 0.7071)
        var path = Path()
        path.move(to: CGPoint(x: center.x - a.dx, y: center.y - a.dy))
        path.addLine(to: CGPoint(x: center.x + a.dx, y: center.y + a.dy))
        path.move(to: CGPoint(x: center.x - b.dx, y: center.y - b.dy))
        path.addLine(to: CGPoint(x: center.x + b.dx, y: center.y + b.dy))
        return path
    }

    /// A circle ending: a dot touching the tip.
    static func endCircle(_ end: (tip: CGPoint, direction: CGVector)) -> CGRect {
        let (tip, direction) = end
        let radius = MermaidGraphic.endingRadius
        return circle(CGPoint(x: tip.x - direction.dx * radius, y: tip.y - direction.dy * radius), radius)
    }

    /// A cylinder's outline: its sides, its bottom's near half and its
    /// top's far half.
    static func cylinder(_ rect: CGRect, depth: CGFloat) -> Path {
        let radius = rect.width / 2
        func arc(_ y: CGFloat, from start: Angle, to end: Angle) -> (inout Path) -> Void {
            { path in
                // Decreasing angles: from the left through the bottom, or
                // from the right through the top, y running down.
                path.addArc(center: .zero, radius: 1, startAngle: start, endAngle: end, clockwise: true,
                            transform: CGAffineTransform(translationX: rect.midX, y: y).scaledBy(x: radius, y: depth))
            }
        }
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + depth))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - depth))
        // Down the left side, along the bottom's near half, up the right
        // side, and back over the top's far half.
        arc(rect.maxY - depth, from: .degrees(180), to: .zero)(&path)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + depth))
        arc(rect.minY + depth, from: .zero, to: .degrees(180))(&path)
        path.closeSubpath()
        return path
    }

    /// An edge's arrowhead: a narrow triangle with its tip on the target.
    static func head(_ end: (tip: CGPoint, direction: CGVector)) -> Path {
        let (tip, direction) = end
        let length = MermaidGraphic.headLength, half = MermaidGraphic.headWidth / 2
        let base = CGPoint(x: tip.x - direction.dx * length, y: tip.y - direction.dy * length)
        var path = Path()
        path.move(to: tip)
        path.addLine(to: CGPoint(x: base.x - direction.dy * half, y: base.y + direction.dx * half))
        path.addLine(to: CGPoint(x: base.x + direction.dy * half, y: base.y - direction.dx * half))
        path.closeSubpath()
        return path
    }

    /// An inheritance/realization triangle or an aggregation/composition diamond.
    static func relationMarker(_ ending: MermaidGraphic.Ending, _ end: (tip: CGPoint, direction: CGVector)) -> Path {
        let (tip, direction) = end
        let triangle = ending == .triangle
        let length = triangle ? MermaidGraphic.triangleLength : MermaidGraphic.diamondLength
        let wing = triangle ? length : length / 2
        let half = MermaidGraphic.relationMarkerWidth / 2
        func point(_ back: CGFloat, _ side: CGFloat) -> CGPoint {
            CGPoint(x: tip.x - direction.dx * back - direction.dy * side,
                    y: tip.y - direction.dy * back + direction.dx * side)
        }
        var path = Path()
        path.move(to: tip)
        path.addLine(to: point(wing, half))
        if !triangle { path.addLine(to: point(length, 0)) }
        path.addLine(to: point(wing, -half))
        path.closeSubpath()
        return path
    }

    /// The inner mark gives the minimum (bar or circle); the mark nearest
    /// the entity gives the maximum (bar or crow's foot).
    static func cardinalityMarker(_ value: ERDiagram.Cardinality, _ end: (tip: CGPoint, direction: CGVector))
        -> (lines: Path, ring: CGRect?) {
        let (tip, direction) = end
        let halfWidth: CGFloat = 4
        let outer: CGFloat = 2, inner: CGFloat = 11
        func point(_ back: CGFloat, _ side: CGFloat = 0) -> CGPoint {
            CGPoint(x: tip.x - direction.dx * back - direction.dy * side,
                    y: tip.y - direction.dy * back + direction.dx * side)
        }
        var lines = Path()
        func bar(_ back: CGFloat) {
            lines.move(to: point(back, -halfWidth))
            lines.addLine(to: point(back, halfWidth))
        }
        if value == .many || value == .optionalMany {
            lines.move(to: point(outer, -halfWidth))
            lines.addLine(to: point(inner - 3))
            lines.addLine(to: point(outer, halfWidth))
        } else {
            bar(outer)
        }
        if value == .optionalOne || value == .optionalMany {
            return (lines, circle(point(inner), 3))
        }
        bar(inner)
        return (lines, nil)
    }

    /// An open arrowhead: the two sides of one, as an asynchronous
    /// message's.
    static func openHead(_ end: (tip: CGPoint, direction: CGVector)) -> Path {
        let (tip, direction) = end
        let length = MermaidGraphic.headLength, half = MermaidGraphic.headWidth / 2
        let base = CGPoint(x: tip.x - direction.dx * length, y: tip.y - direction.dy * length)
        var path = Path()
        path.move(to: CGPoint(x: base.x - direction.dy * half, y: base.y + direction.dx * half))
        path.addLine(to: tip)
        path.addLine(to: CGPoint(x: base.x + direction.dy * half, y: base.y - direction.dx * half))
        return path
    }

    /// A stick figure filling rect: a head, a body, arms, and legs.
    static func actor(_ rect: CGRect) -> Path {
        let headRadius = rect.width / 4
        let neck = rect.minY + 1 + headRadius * 2
        let hips = rect.minY + rect.height * 0.68
        let arms = neck + (hips - neck) * 0.3
        var path = Path(ellipseIn: CGRect(x: rect.midX - headRadius, y: rect.minY + 1, width: headRadius * 2,
                                          height: headRadius * 2))
        path.move(to: CGPoint(x: rect.midX, y: neck))
        path.addLine(to: CGPoint(x: rect.midX, y: hips))
        path.move(to: CGPoint(x: rect.minX + 1, y: arms))
        path.addLine(to: CGPoint(x: rect.maxX - 1, y: arms))
        path.move(to: CGPoint(x: rect.minX + 3, y: rect.maxY - 1))
        path.addLine(to: CGPoint(x: rect.midX, y: hips))
        path.addLine(to: CGPoint(x: rect.maxX - 3, y: rect.maxY - 1))
        return path
    }

    /// A `rect` band's tint: the card mixed with its hue, at the theme's
    /// accents' lightness, or with the neutral color, a little more for
    /// each band it is inside, so a band inside another shows its own hue.
    static func categoricalColor(_ hue: MermaidGraphic.Hue, dark: Bool) -> Color {
        let rgb = OKLCH.rgb(lightness: dark ? 0.72 : 0.6, chroma: 0.15, hue: hue.angle)
        return Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)
    }

    static func bandColor(_ hue: MermaidGraphic.Hue?, depth: Int, dark: Bool, card: Color, neutral: Color) -> Color {
        let amount = (dark ? 0.2 : 0.16) + 0.06 * Double(min(depth, 3))
        guard let hue else { return card.mix(with: neutral, by: amount * 0.6) }
        let rgb = OKLCH.rgb(lightness: dark ? 0.7 : 0.62, chroma: 0.14, hue: hue.angle)
        return card.mix(with: Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue), by: amount)
    }
}
