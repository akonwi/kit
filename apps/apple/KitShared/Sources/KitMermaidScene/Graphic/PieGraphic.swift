import CoreGraphics
import Foundation
import KitMermaid

/// Native layout for Mermaid pie charts.
enum PieGraphic {
    private static let hues = MermaidGraphic.Hue.allCases

    static func make(_ diagram: PieDiagram, fonts: MermaidGraphic.Fonts, compact: Bool,
                     budget: LayoutBudget) throws -> MermaidGraphic {
        try budget.check()
        let margin = LayeredGraphic.margin
        let radius: CGFloat = compact ? 74 : 92
        let diameter = radius * 2
        let lineHeight = GraphicText.lineHeight(fonts.node)
        let swatch: CGFloat = 14
        let chipGap: CGFloat = 9

        let legendText = diagram.slices.map { slice in
            let percent = diagram.percent(of: slice)
            return diagram.showData ? "\(slice.label) — \(slice.rawValue) (\(percent)%)" : "\(slice.label) — \(percent)%"
        }
        let measured = legendText.map { GraphicText.wrap([$0], fonts.node, limit: compact ? 250 : 330) }
        let legendWidth = (measured.flatMap { $0 }.map(\.width).max() ?? 0) + swatch + chipGap
        let rowHeights = measured.map { max(24, lineHeight * CGFloat($0.count) + 6) }
        let legendHeight = rowHeights.reduce(0, +)
        let bodyGap: CGFloat = compact ? 18 : 30
        let bodyWidth = compact ? max(diameter, legendWidth) : diameter + bodyGap + legendWidth
        let bodyHeight = compact ? diameter + bodyGap + legendHeight : max(diameter, legendHeight)

        let titleLine = GraphicText.lineHeight(fonts.title)
        let titleLines = diagram.title.isEmpty ? [] : GraphicText.wrap([diagram.title], fonts.title, limit: bodyWidth)
        let titleHeight = titleLines.isEmpty ? 0 : titleLine * CGFloat(titleLines.count) + LayeredGraphic.titleGap
        let width = bodyWidth + margin * 2
        let height = bodyHeight + titleHeight + margin * 2
        guard width <= LayeredGraphic.maxSide, height <= LayeredGraphic.maxSide,
              width * height <= LayeredGraphic.maxArea else { throw NotDrawn(reason: "the diagram is too large to draw") }

        let bodyTop = margin + titleHeight
        let center = CGPoint(x: margin + (compact ? bodyWidth / 2 : radius), y: bodyTop + radius)
        let legendX = compact ? margin + (bodyWidth - legendWidth) / 2 : margin + diameter + bodyGap
        let legendY = compact ? bodyTop + diameter + bodyGap : bodyTop + (bodyHeight - legendHeight) / 2
        var elements: [MermaidGraphic.Element] = []
        var hits: [MermaidGraphic.Hit] = []
        var angle: CGFloat = 0
        var accumulated = 0
        var rowY = legendY

        for (index, slice) in diagram.slices.enumerated() {
            let hue = hues[index % hues.count]
            accumulated += slice.value
            let end = CGFloat(accumulated) / CGFloat(diagram.total) * 2 * .pi
            if end > angle {
                elements.append(.sector(center: center, radius: radius, start: angle, end: end, hue: hue))
                hits.append(.init(part: Part(.node, index), shape: .sector(center: center, radius: radius, start: angle, end: end)))
            }
            angle = end

            let row = CGRect(x: legendX, y: rowY, width: legendWidth, height: rowHeights[index])
            rowY += row.height
            let lines = measured[index]
            let top = row.midY - lineHeight * CGFloat(lines.count) / 2
            let chip = CGRect(x: row.minX, y: top + (lineHeight - swatch) / 2, width: swatch, height: swatch)
            elements.append(.swatch(chip, hue))
            for (i, line) in lines.enumerated() {
                elements.append(.text(line.text, at: CGPoint(x: chip.maxX + chipGap + line.width / 2,
                                                             y: top + lineHeight * (CGFloat(i) + 0.5)), .node))
            }
            hits.append(.init(part: Part(.node, index), shape: .box(row)))
        }
        for (row, line) in titleLines.enumerated() {
            elements.append(.text(line.text, at: CGPoint(x: width / 2, y: margin + titleLine * (CGFloat(row) + 0.5)), .title))
        }
        var summary = "Pie chart"
        if !diagram.title.isEmpty { summary += ", \(diagram.title)" }
        summary += ", \(diagram.slices.count) slice\(diagram.slices.count == 1 ? "" : "s")"
        return MermaidGraphic(size: CGSize(width: width.rounded(.up), height: height.rounded(.up)),
                              elements: elements, hits: hits, summary: summary)
    }
}
