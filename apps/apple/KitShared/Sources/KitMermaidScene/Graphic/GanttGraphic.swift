import CoreGraphics
import Foundation
import KitMermaid

/// Native layout for Mermaid Gantt charts.
enum GanttGraphic {
    private enum Row {
        case section(Int, GanttDiagram.Section)
        case task(Int, GanttDiagram.Task)
    }

    static func make(_ diagram: GanttDiagram, fonts: MermaidGraphic.Fonts, compact: Bool,
                     budget: LayoutBudget) throws -> MermaidGraphic {
        try budget.check()
        let margin = LayeredGraphic.margin
        let lineHeight = GraphicText.lineHeight(fonts.node)
        let labelLimit: CGFloat = compact ? 90 : 210
        let timelineWidth: CGFloat = compact ? 180 : 440
        let gap: CGFloat = compact ? 8 : 20
        let axisHeight: CGFloat = 42
        let titleLine = GraphicText.lineHeight(fonts.title)

        let usedSections = Set(diagram.tasks.compactMap(\.section))
        var rows: [Row] = diagram.sections.enumerated().compactMap { index, section in
            usedSections.contains(index) ? .section(index, section) : nil
        } + diagram.tasks.enumerated().map { .task($0.offset, $0.element) }
        rows.sort {
            switch ($0, $1) {
            case (.section(_, let a), .section(_, let b)): a.declarationIndex < b.declarationIndex
            case (.section(_, let a), .task(_, let b)): a.declarationIndex < b.declarationIndex
            case (.task(_, let a), .section(_, let b)): a.declarationIndex < b.declarationIndex
            case (.task(_, let a), .task(_, let b)): a.declarationIndex < b.declarationIndex
            }
        }
        let taskLines: [[GraphicText.Line]] = diagram.tasks.map {
            GraphicText.wrap([$0.label], fonts.node, limit: labelLimit)
        }
        let sectionLines: [[GraphicText.Line]] = diagram.sections.map {
            GraphicText.wrap([$0.name], fonts.node, limit: labelLimit)
        }
        let visibleLines = taskLines.flatMap { $0 } + usedSections.flatMap { sectionLines[$0] }
        let labelWidth = max(70, visibleLines.map(\.width).max() ?? 0)
        let bodyWidth = labelWidth + gap + timelineWidth
        let titleLines = diagram.title.isEmpty ? [] : GraphicText.wrap([diagram.title], fonts.title, limit: bodyWidth)
        let titleHeight = titleLines.isEmpty ? 0 : titleLine * CGFloat(titleLines.count) + LayeredGraphic.titleGap

        var rowHeights: [CGFloat] = []
        for row in rows {
            switch row {
            case .section(let index, _):
                rowHeights.append(lineHeight * CGFloat(sectionLines[index].count) + 12)
            case .task(let index, _):
                rowHeights.append(max(32, lineHeight * CGFloat(taskLines[index].count) + 8))
            }
        }
        let width = bodyWidth + margin * 2
        let height = margin * 2 + titleHeight + axisHeight + rowHeights.reduce(0, +)
        guard width <= LayeredGraphic.maxSide, height <= LayeredGraphic.maxSide,
              width * height <= LayeredGraphic.maxArea else { throw NotDrawn(reason: "the diagram is too large to draw") }

        let chartX = margin + labelWidth + gap
        let axisY = margin + titleHeight + axisHeight - 18
        let first = diagram.tasks.map(\.start).min()!
        let last = diagram.tasks.map(\.end).max()!
        let span = GanttDiagram.days(from: first, to: last)
        func x(_ day: GanttDiagram.Day) -> CGFloat {
            chartX + CGFloat(GanttDiagram.days(from: first, to: day)) / CGFloat(max(1, span)) * timelineWidth
        }

        var elements: [MermaidGraphic.Element] = []
        var hits: [MermaidGraphic.Hit] = []
        for (index, line) in titleLines.enumerated() {
            elements.append(.text(line.text, at: CGPoint(x: width / 2,
                                                          y: margin + titleLine * (CGFloat(index) + 0.5)), .title))
        }
        elements.append(.rule(CGPoint(x: chartX, y: axisY), CGPoint(x: chartX + timelineWidth, y: axisY)))
        let dateWidth = GraphicText.width(first.label, fonts.node)
        // End labels are shifted inward by half their width, so the intervals next to them
        // need another half-label of clearance beyond the usual label width.
        let labelTickLimit = max(2, Int(timelineWidth / (dateWidth * 1.5 + 8)) + 1)
        let tickCount = span == 0 ? 1 : min(6, labelTickLimit, span + 1)
        for tick in 0..<tickCount {
            let offset = tickCount == 1 ? 0 : Int((Double(span) * Double(tick) / Double(tickCount - 1)).rounded())
            guard let day = GanttDiagram.add(days: offset, to: first) else { continue }
            let tickX = x(day)
            elements.append(.rule(CGPoint(x: tickX, y: axisY - 3), CGPoint(x: tickX, y: axisY + 3)))
            let measured = GraphicText.width(day.label, fonts.node)
            let centered = min(max(tickX, chartX + measured / 2), chartX + timelineWidth - measured / 2)
            elements.append(.text(day.label, at: CGPoint(x: centered, y: axisY - lineHeight / 2 - 5), .label))
        }

        var y = axisY + 12
        for (rowIndex, row) in rows.enumerated() {
            try budget.check()
            let rowHeight = rowHeights[rowIndex]
            let middle = y + rowHeight / 2
            switch row {
            case .section(let index, _):
                let lines = sectionLines[index]
                let top = middle - lineHeight * CGFloat(lines.count) / 2
                for (lineIndex, line) in lines.enumerated() {
                    elements.append(.text(line.text,
                                          at: CGPoint(x: margin + line.width / 2,
                                                      y: top + lineHeight * (CGFloat(lineIndex) + 0.5)), .group))
                }
            case .task(let index, let task):
                let lines = taskLines[index]
                let top = middle - lineHeight * CGFloat(lines.count) / 2
                for (lineIndex, line) in lines.enumerated() {
                    elements.append(.text(line.text,
                                          at: CGPoint(x: margin + line.width / 2,
                                                      y: top + lineHeight * (CGFloat(lineIndex) + 0.5)), .node))
                }
                let startX = x(task.start), endX = x(task.end)
                let barHeight: CGFloat = 16
                if task.milestone {
                    let size: CGFloat = 16
                    elements.append(.node(.diamond, CGRect(x: startX - size / 2, y: middle - size / 2,
                                                           width: size, height: size)))
                } else {
                    elements.append(.band(CGRect(x: startX, y: middle - barHeight / 2,
                                                 width: max(3, endX - startX), height: barHeight),
                                          MermaidGraphic.Hue.allCases[index % MermaidGraphic.Hue.allCases.count], depth: 1))
                }
                hits.append(.init(part: Part(.node, index),
                                  shape: .box(CGRect(x: margin, y: y, width: labelWidth, height: rowHeight))))
                let plotStart = task.milestone ? startX - 8 : startX
                let plotEnd = task.milestone ? startX + 8 : max(startX + 3, endX)
                hits.append(.init(part: Part(.node, index),
                                  shape: .box(CGRect(x: plotStart, y: y,
                                                   width: plotEnd - plotStart, height: rowHeight))))
            }
            y += rowHeight
        }
        var summary = "Gantt chart"
        if !diagram.title.isEmpty { summary += ", \(diagram.title)" }
        summary += ", \(diagram.tasks.count) task\(diagram.tasks.count == 1 ? "" : "s")"
        return MermaidGraphic(size: CGSize(width: width.rounded(.up), height: height.rounded(.up)),
                              elements: elements, hits: hits, summary: summary)
    }
}
