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
    let colors: [MermaidScene.Ink: Color]
    let dark: Bool

    /// colors maps each ink to the theme's color for it; dark deepens the
    /// shadow that lifts states from the card.
    public init(graphic: MermaidGraphic, fonts: MermaidGraphic.Fonts, colors: [MermaidScene.Ink: Color], dark: Bool) {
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
                     colors: [MermaidScene.Ink: Color], dark: Bool) {
        func ink(_ value: MermaidScene.Ink) -> Color { colors[value, default: .primary] }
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
                switch edge.ending {
                case .arrow: context.fill(head(edge), with: .color(ink(.line)))
                case .cross: context.stroke(cross(edge), with: .color(ink(.line)), style: style(.solid))
                case .circle: context.fill(Path(ellipseIn: endCircle(edge)), with: .color(ink(.line)))
                case .none: break
                }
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
                let color = role == .label || role == .group ? ink(.secondary) : ink(.text)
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

    /// An edge's line, stopping inside its ending: where an arrowhead
    /// begins to narrow, at a cross's middle, or at a circle's middle.
    static func path(_ edge: MermaidGraphic.Edge) -> Path {
        let back: CGFloat = switch edge.ending {
        case .arrow: MermaidGraphic.headLength * 0.6
        case .cross: MermaidGraphic.endingRadius
        case .circle: MermaidGraphic.endingRadius
        case .none: 0
        }
        var path = Path()
        path.move(to: edge.start)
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
    static func cross(_ edge: MermaidGraphic.Edge) -> Path {
        let (tip, direction) = edge.head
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
    static func endCircle(_ edge: MermaidGraphic.Edge) -> CGRect {
        let (tip, direction) = edge.head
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
    static func head(_ edge: MermaidGraphic.Edge) -> Path {
        let (tip, direction) = edge.head
        let length = MermaidGraphic.headLength, half = MermaidGraphic.headWidth / 2
        let base = CGPoint(x: tip.x - direction.dx * length, y: tip.y - direction.dy * length)
        var path = Path()
        path.move(to: tip)
        path.addLine(to: CGPoint(x: base.x - direction.dy * half, y: base.y + direction.dx * half))
        path.addLine(to: CGPoint(x: base.x + direction.dy * half, y: base.y - direction.dx * half))
        path.closeSubpath()
        return path
    }
}

/// Where a drawn diagram's parts are, for Annotate mode: on Kit's cell
/// layout, or on a graphic.
public enum MermaidPartMap {
    case cells(KitMermaid.Canvas, MermaidScene.Metrics)
    case graphic(MermaidGraphic)

    public func highlight(_ part: Part) -> MermaidHighlight {
        switch self {
        case .cells(let drawing, let metrics): MermaidHighlight(part, in: drawing, metrics: metrics)
        case .graphic(let graphic): graphic.highlight(part)
        }
    }

    public func part(at point: CGPoint) -> Part? {
        switch self {
        case .cells(let drawing, let metrics): MermaidHighlight.part(at: point, in: drawing, metrics: metrics)
        case .graphic(let graphic): graphic.part(at: point)
        }
    }
}
