import CoreGraphics
import CoreText
import Foundation
import GhosttyVt

/// Draws into any CGContext, including an offscreen bitmap with no window.
struct GridDrawing {
    let font: CTFont
    let text: CGColor
    let background: CGColor
    let cellSize: CGSize

    func draw(_ frame: [[TerminalGrid.Cell]], in context: CGContext, size: CGSize) {
        context.setFillColor(background)
        context.fill(CGRect(origin: .zero, size: size))
        for (row, cells) in frame.enumerated() {
            for (column, cell) in cells.enumerated() where cell.background != nil {
                context.setFillColor(color(cell.background) ?? background)
                context.fill(rect(column, row, size))
            }
        }
        context.textMatrix = .identity
        for (row, cells) in frame.enumerated() {
            for (column, cell) in cells.enumerated() where !cell.text.isEmpty {
                let origin = rect(column, row, size).origin
                let attributed = NSAttributedString(string: cell.text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(cell.foreground) ?? text
                ])
                context.textPosition = CGPoint(x: origin.x, y: origin.y + CTFontGetDescent(font))
                CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            }
        }
    }

    private func rect(_ column: Int, _ row: Int, _ size: CGSize) -> CGRect {
        CGRect(x: CGFloat(column) * cellSize.width,
               y: size.height - CGFloat(row + 1) * cellSize.height,
               width: cellSize.width, height: cellSize.height)
    }

    private func color(_ rgb: GhosttyColorRgb?) -> CGColor? {
        rgb.map { CGColor(srgbRed: CGFloat($0.r) / 255, green: CGFloat($0.g) / 255, blue: CGFloat($0.b) / 255, alpha: 1) }
    }
}
