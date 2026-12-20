import CoreGraphics
import Foundation
import KitMermaid

/// Native, vertical layout for Mermaid timelines.
enum TimelineGraphic {
    private enum Row {
        case section(Int, TimelineDiagram.Section)
        case period(Int, TimelineDiagram.Period)
    }

    static func make(_ diagram: TimelineDiagram, fonts: MermaidGraphic.Fonts, compact: Bool,
                     budget: LayoutBudget) throws -> MermaidGraphic {
        try budget.check()
        let margin = LayeredGraphic.margin
        let lineHeight = GraphicText.lineHeight(fonts.node)
        let bodyWidth: CGFloat = compact ? 264 : 420
        let spineX = margin + (compact ? 10 : 14)
        let contentX = spineX + (compact ? 18 : 24)
        let contentWidth = bodyWidth - (contentX - margin)
        let noteInset: CGFloat = compact ? 8 : 14
        let noteWidth = contentWidth - noteInset
        let textPadding: CGFloat = 8

        let usedSections = Set(diagram.periods.compactMap(\.section))
        var rows: [Row] = diagram.sections.enumerated().compactMap { index, section in
            usedSections.contains(index) ? .section(index, section) : nil
        } + diagram.periods.enumerated().map { .period($0.offset, $0.element) }
        rows.sort {
            switch ($0, $1) {
            case (.section(_, let a), .section(_, let b)): a.declarationIndex < b.declarationIndex
            case (.section(_, let a), .period(_, let b)): a.declarationIndex < b.declarationIndex
            case (.period(_, let a), .section(_, let b)): a.declarationIndex < b.declarationIndex
            case (.period(_, let a), .period(_, let b)): a.declarationIndex < b.declarationIndex
            }
        }

        let titleLines = diagram.title.isEmpty ? [] : GraphicText.wrap([diagram.title], fonts.title, limit: bodyWidth)
        let titleLineHeight = GraphicText.lineHeight(fonts.title)
        let titleHeight = titleLines.isEmpty ? 0 : titleLineHeight * CGFloat(titleLines.count) + LayeredGraphic.titleGap
        let sectionLines = diagram.sections.map { GraphicText.wrap([$0.name], fonts.node, limit: contentWidth) }
        let periodLines = diagram.periods.map { GraphicText.wrap([$0.label], fonts.node, limit: contentWidth) }
        let eventLines = diagram.events.map {
            GraphicText.wrap([$0.text], fonts.node, limit: max(1, noteWidth - textPadding * 2))
        }

        var rowHeights: [CGFloat] = []
        for row in rows {
            switch row {
            case .section(let index, _):
                rowHeights.append(lineHeight * CGFloat(sectionLines[index].count) + 14)
            case .period(let index, let period):
                var height = max(28, lineHeight * CGFloat(periodLines[index].count) + 8)
                for event in period.events {
                    height += max(30, lineHeight * CGFloat(eventLines[event].count) + textPadding * 2) + 6
                }
                rowHeights.append(height)
            }
        }
        let height = margin * 2 + titleHeight + rowHeights.reduce(0, +)
        let width = bodyWidth + margin * 2
        guard width <= LayeredGraphic.maxSide, height <= LayeredGraphic.maxSide,
              width * height <= LayeredGraphic.maxArea else { throw NotDrawn(reason: "the diagram is too large to draw") }

        var elements: [MermaidGraphic.Element] = []
        var hits: [MermaidGraphic.Hit] = []
        for (index, line) in titleLines.enumerated() {
            elements.append(.text(line.text, at: CGPoint(x: width / 2,
                                                          y: margin + titleLineHeight * (CGFloat(index) + 0.5)), .title))
        }
        let bodyTop = margin + titleHeight
        let bodyBottom = height - margin
        if !diagram.periods.isEmpty {
            elements.append(.rule(CGPoint(x: spineX, y: bodyTop), CGPoint(x: spineX, y: bodyBottom)))
        }

        var y = bodyTop
        for (rowIndex, row) in rows.enumerated() {
            try budget.check()
            switch row {
            case .section(let index, _):
                let lines = sectionLines[index]
                let top = y + 7
                for (lineIndex, line) in lines.enumerated() {
                    elements.append(.text(line.text,
                                          at: CGPoint(x: contentX + line.width / 2,
                                                      y: top + lineHeight * (CGFloat(lineIndex) + 0.5)), .group))
                }
            case .period(let index, let period):
                let lines = periodLines[index]
                let periodHeight = max(28, lineHeight * CGFloat(lines.count) + 8)
                let dotSize: CGFloat = 10
                let middle = y + periodHeight / 2
                elements.append(.node(.circle, CGRect(x: spineX - dotSize / 2, y: middle - dotSize / 2,
                                                       width: dotSize, height: dotSize)))
                let top = middle - lineHeight * CGFloat(lines.count) / 2
                for (lineIndex, line) in lines.enumerated() {
                    elements.append(.text(line.text,
                                          at: CGPoint(x: contentX + line.width / 2,
                                                      y: top + lineHeight * (CGFloat(lineIndex) + 0.5)), .node))
                }
                hits.append(.init(part: Part(.node, index),
                                  shape: .box(CGRect(x: spineX - dotSize / 2, y: y,
                                                   width: width - margin - (spineX - dotSize / 2),
                                                   height: periodHeight))))
                var eventY = y + periodHeight
                for event in period.events {
                    let lines = eventLines[event]
                    let boxHeight = max(30, lineHeight * CGFloat(lines.count) + textPadding * 2)
                    let rect = CGRect(x: contentX + noteInset, y: eventY + 3,
                                      width: noteWidth, height: boxHeight)
                    elements.append(.note(rect))
                    let textTop = rect.midY - lineHeight * CGFloat(lines.count) / 2
                    for (lineIndex, line) in lines.enumerated() {
                        elements.append(.text(line.text,
                                              at: CGPoint(x: rect.minX + textPadding + line.width / 2,
                                                          y: textTop + lineHeight * (CGFloat(lineIndex) + 0.5)), .note))
                    }
                    hits.append(.init(part: Part(.note, event), shape: .box(rect)))
                    eventY += boxHeight + 6
                }
            }
            y += rowHeights[rowIndex]
        }
        var summary = "Timeline"
        if !diagram.title.isEmpty { summary += ", \(diagram.title)" }
        summary += ", \(diagram.periods.count) period\(diagram.periods.count == 1 ? "" : "s")"
        return MermaidGraphic(size: CGSize(width: width.rounded(.up), height: height.rounded(.up)),
                              elements: elements, hits: hits, summary: summary)
    }
}
