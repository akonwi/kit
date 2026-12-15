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
        let line = StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round)
        for element in graphic.elements {
            switch element {
            case .edge(let edge):
                context.stroke(path(edge), with: .color(ink(.line)), style: line)
                context.fill(head(edge), with: .color(ink(.line)))
            case .plate(let rect):
                context.fill(Path(roundedRect: rect, cornerRadius: 4, style: .continuous), with: .color(ink(.card)))
            case .node(.box(let radius), let rect):
                let shape = Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
                context.drawLayer { layer in
                    layer.addFilter(.shadow(color: .black.opacity(dark ? 0.35 : 0.07), radius: 2, y: 1))
                    layer.fill(shape, with: .color(ink(.nodeFill)))
                }
                context.stroke(shape, with: .color(ink(.nodeStroke)), lineWidth: 1)
            case .node(.dot, let rect):
                context.fill(Path(ellipseIn: rect), with: .color(ink(.text)))
            case .node(.ring, let rect):
                let center = CGPoint(x: rect.midX, y: rect.midY), radius = rect.width / 2
                context.fill(Path(ellipseIn: rect), with: .color(ink(.card)))
                context.stroke(Path(ellipseIn: circle(center, radius - 0.75)), with: .color(ink(.text)), lineWidth: 1.5)
                context.fill(Path(ellipseIn: circle(center, radius * 0.55)), with: .color(ink(.text)))
            case .text(let text, let point, let role):
                let color = role == .label ? ink(.secondary) : ink(.text)
                let resolved = context.resolve(Text(text).font(Font(fonts.font(role))).foregroundColor(color))
                context.draw(resolved, at: point, anchor: .center)
            }
        }
    }

    private static func circle(_ center: CGPoint, _ radius: CGFloat) -> CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    /// An edge's line, stopping where its arrowhead begins.
    static func path(_ edge: MermaidGraphic.Edge) -> Path {
        var path = Path()
        path.move(to: edge.start)
        for (index, curve) in edge.curves.enumerated() {
            var end = curve.end
            if index == edge.curves.count - 1 {
                let head = edge.head
                end = CGPoint(x: head.tip.x - head.direction.dx * MermaidGraphic.headLength * 0.6,
                              y: head.tip.y - head.direction.dy * MermaidGraphic.headLength * 0.6)
            }
            path.addCurve(to: end, control1: curve.control1, control2: curve.control2)
        }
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
