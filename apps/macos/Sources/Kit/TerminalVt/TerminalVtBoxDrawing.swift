import CoreGraphics
import Foundation

/// Procedural pixel-snapped renderer for Unicode Block Elements (U+2580–U+259F)
/// and common Box Drawing characters (U+2500–U+257F).
///
/// Drawing these directly in Core Graphics aligned to the exact cell rectangle
/// avoids font-metric seams and half-block striping across card edges, rules,
/// and toast borders.
enum TerminalVtBoxDrawing {
    static func draw(
        text: String,
        in rect: CGRect,
        color: CGColor,
        context: CGContext,
        scale: CGFloat
    ) -> Bool {
        let scalars = text.unicodeScalars
        guard scalars.count == 1, let scalar = scalars.first else { return false }
        let value = scalar.value
        guard (0x2500...0x259F).contains(value) else { return false }

        let snapped = snap(rect, scale: scale)
        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldAntialias(false)
        context.setFillColor(color)

        if (0x2580...0x259F).contains(value) {
            return drawBlock(value, in: snapped, color: color, context: context, scale: scale)
        }
        return drawBox(value, in: snapped, context: context, scale: scale)
    }

    private static func snap(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let s = max(1, scale)
        let minX = round(rect.minX * s) / s
        let minY = round(rect.minY * s) / s
        let maxX = round(rect.maxX * s) / s
        let maxY = round(rect.maxY * s) / s
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func fill(_ context: CGContext, _ rect: CGRect) {
        if rect.width > 0 && rect.height > 0 {
            context.fill(rect)
        }
    }

    // MARK: - Block Elements (U+2580–U+259F)

    private static func drawBlock(
        _ value: UInt32,
        in r: CGRect,
        color: CGColor,
        context: CGContext,
        scale: CGFloat
    ) -> Bool {
        let s = max(1, scale)
        func px(_ v: CGFloat) -> CGFloat { round(v * s) / s }
        let midX = px(r.midX)
        let midY = px(r.midY)

        switch value {
        case 0x2580: // ▀ upper half
            fill(context, CGRect(x: r.minX, y: r.minY, width: r.width, height: midY - r.minY))
        case 0x2581...0x2587: // ▁▂▃▄▅▆▇ lower 1/8...7/8
            let fraction = CGFloat(value - 0x2580) / 8.0
            let h = px(r.height * fraction)
            fill(context, CGRect(x: r.minX, y: r.maxY - h, width: r.width, height: h))
        case 0x2588: // █ full block
            fill(context, r)
        case 0x2589...0x258F: // ▉▊▋▌▍▎▏ left 7/8...1/8
            let fraction = CGFloat(0x2590 - value) / 8.0
            let w = px(r.width * fraction)
            fill(context, CGRect(x: r.minX, y: r.minY, width: w, height: r.height))
        case 0x2590: // ▐ right half
            fill(context, CGRect(x: midX, y: r.minY, width: r.maxX - midX, height: r.height))
        case 0x2591: // ░ light shade
            context.setFillColor(color.copy(alpha: color.alpha * 0.25) ?? color)
            fill(context, r)
        case 0x2592: // ▒ medium shade
            context.setFillColor(color.copy(alpha: color.alpha * 0.5) ?? color)
            fill(context, r)
        case 0x2593: // ▓ dark shade
            context.setFillColor(color.copy(alpha: color.alpha * 0.75) ?? color)
            fill(context, r)
        case 0x2594: // ▔ upper 1/8
            let h = max(1 / s, px(r.height / 8.0))
            fill(context, CGRect(x: r.minX, y: r.minY, width: r.width, height: h))
        case 0x2595: // ▕ right 1/8
            let w = max(1 / s, px(r.width / 8.0))
            fill(context, CGRect(x: r.maxX - w, y: r.minY, width: w, height: r.height))
        case 0x2596...0x259F: // quadrant blocks
            let ul = CGRect(x: r.minX, y: r.minY, width: midX - r.minX, height: midY - r.minY)
            let ur = CGRect(x: midX, y: r.minY, width: r.maxX - midX, height: midY - r.minY)
            let ll = CGRect(x: r.minX, y: midY, width: midX - r.minX, height: r.maxY - midY)
            let lr = CGRect(x: midX, y: midY, width: r.maxX - midX, height: r.maxY - midY)
            let mask: Int
            switch value {
            case 0x2596: mask = 0b0010 // ▖ LL
            case 0x2597: mask = 0b0001 // ▗ LR
            case 0x2598: mask = 0b1000 // ▘ UL
            case 0x2599: mask = 0b1011 // ▙ UL LL LR
            case 0x259A: mask = 0b1001 // ▚ UL LR
            case 0x259B: mask = 0b1110 // ▛ UL UR LL
            case 0x259C: mask = 0b1101 // ▜ UL UR LR
            case 0x259D: mask = 0b0100 // ▝ UR
            case 0x259E: mask = 0b0110 // ▞ UR LL
            case 0x259F: mask = 0b0111 // ▟ UR LL LR
            default: return false
            }
            if mask & 0b1000 != 0 { fill(context, ul) }
            if mask & 0b0100 != 0 { fill(context, ur) }
            if mask & 0b0010 != 0 { fill(context, ll) }
            if mask & 0b0001 != 0 { fill(context, lr) }
        default:
            return false
        }
        return true
    }

    // MARK: - Box Drawing (U+2500–U+257F)

    private struct LineMask {
        var left: Int = 0   // 0 none, 1 light, 2 heavy, 3 double
        var right: Int = 0
        var up: Int = 0
        var down: Int = 0
    }

    private static func drawBox(
        _ value: UInt32,
        in r: CGRect,
        context: CGContext,
        scale: CGFloat
    ) -> Bool {
        guard let mask = boxMask(value) else { return false }
        let s = max(1, scale)
        func px(_ v: CGFloat) -> CGFloat { round(v * s) / s }
        let lightW = max(1 / s, px(1.0))
        let heavyW = max(2 / s, px(2.0))
        let cx = px(r.midX - lightW / 2)
        let cy = px(r.midY - lightW / 2)
        let hcx = px(r.midX - heavyW / 2)
        let hcy = px(r.midY - heavyW / 2)
        let gap = max(1 / s, px(1.0))

        func drawH(from x1: CGFloat, to x2: CGFloat, weight: Int) {
            switch weight {
            case 1:
                fill(context, CGRect(x: x1, y: cy, width: x2 - x1, height: lightW))
            case 2:
                fill(context, CGRect(x: x1, y: hcy, width: x2 - x1, height: heavyW))
            case 3:
                let topY = px(cy - gap)
                let botY = px(cy + gap)
                fill(context, CGRect(x: x1, y: topY, width: x2 - x1, height: lightW))
                fill(context, CGRect(x: x1, y: botY, width: x2 - x1, height: lightW))
            default: break
            }
        }

        func drawV(from y1: CGFloat, to y2: CGFloat, weight: Int) {
            switch weight {
            case 1:
                fill(context, CGRect(x: cx, y: y1, width: lightW, height: y2 - y1))
            case 2:
                fill(context, CGRect(x: hcx, y: y1, width: heavyW, height: y2 - y1))
            case 3:
                let leftX = px(cx - gap)
                let rightX = px(cx + gap)
                fill(context, CGRect(x: leftX, y: y1, width: lightW, height: y2 - y1))
                fill(context, CGRect(x: rightX, y: y1, width: lightW, height: y2 - y1))
            default: break
            }
        }

        let centerX = max(mask.up, mask.down) == 2 ? hcx + heavyW : cx + lightW
        let centerXMin = max(mask.up, mask.down) == 2 ? hcx : cx
        let centerY = max(mask.left, mask.right) == 2 ? hcy + heavyW : cy + lightW
        let centerYMin = max(mask.left, mask.right) == 2 ? hcy : cy

        if mask.left > 0 { drawH(from: r.minX, to: centerX, weight: mask.left) }
        if mask.right > 0 { drawH(from: centerXMin, to: r.maxX, weight: mask.right) }
        if mask.up > 0 { drawV(from: r.minY, to: centerY, weight: mask.up) }
        if mask.down > 0 { drawV(from: centerYMin, to: r.maxY, weight: mask.down) }
        return true
    }

    private static func boxMask(_ value: UInt32) -> LineMask? {
        switch value {
        case 0x2500: return LineMask(left: 1, right: 1) // ─
        case 0x2501: return LineMask(left: 2, right: 2) // ━
        case 0x2502: return LineMask(up: 1, down: 1)    // │
        case 0x2503: return LineMask(up: 2, down: 2)    // ┃
        case 0x250C, 0x256D: return LineMask(right: 1, down: 1) // ┌ ╭
        case 0x250F: return LineMask(right: 2, down: 2) // ┏
        case 0x2510, 0x256E: return LineMask(left: 1, down: 1)  // ┐ ╮
        case 0x2513: return LineMask(left: 2, down: 2)  // ┓
        case 0x2514, 0x2570: return LineMask(right: 1, up: 1)   // └ ╰
        case 0x2517: return LineMask(right: 2, up: 2)   // ┗
        case 0x2518, 0x256F: return LineMask(left: 1, up: 1)    // ┘ ╯
        case 0x251B: return LineMask(left: 2, up: 2)    // ┛
        case 0x251C: return LineMask(right: 1, up: 1, down: 1)  // ├
        case 0x2520: return LineMask(right: 1, up: 2, down: 2)  // ┠
        case 0x2523: return LineMask(right: 2, up: 2, down: 2)  // ┣
        case 0x2524: return LineMask(left: 1, up: 1, down: 1)   // ┤
        case 0x2528: return LineMask(left: 1, up: 2, down: 2)   // ┨
        case 0x252B: return LineMask(left: 2, up: 2, down: 2)   // ┫
        case 0x252C: return LineMask(left: 1, right: 1, down: 1) // ┬
        case 0x2533: return LineMask(left: 2, right: 2, down: 2) // ┳
        case 0x2534: return LineMask(left: 1, right: 1, up: 1)   // ┴
        case 0x253B: return LineMask(left: 2, right: 2, up: 2)   // ┻
        case 0x253C: return LineMask(left: 1, right: 1, up: 1, down: 1) // ┼
        case 0x254B: return LineMask(left: 2, right: 2, up: 2, down: 2) // ╋
        case 0x2550: return LineMask(left: 3, right: 3) // ═
        case 0x2551: return LineMask(up: 3, down: 3)    // ║
        case 0x2554: return LineMask(right: 3, down: 3) // ╔
        case 0x2557: return LineMask(left: 3, down: 3)  // ╗
        case 0x255A: return LineMask(right: 3, up: 3)   // ╚
        case 0x255D: return LineMask(left: 3, up: 3)    // ╝
        case 0x2560: return LineMask(right: 3, up: 3, down: 3) // ╠
        case 0x2563: return LineMask(left: 3, up: 3, down: 3)  // ╣
        case 0x2566: return LineMask(left: 3, right: 3, down: 3) // ╦
        case 0x2569: return LineMask(left: 3, right: 3, up: 3)   // ╩
        case 0x256C: return LineMask(left: 3, right: 3, up: 3, down: 3) // ╬
        case 0x2574: return LineMask(left: 1)  // ╴
        case 0x2575: return LineMask(up: 1)    // ╵
        case 0x2576: return LineMask(right: 1) // ╶
        case 0x2577: return LineMask(down: 1)  // ╷
        case 0x2578: return LineMask(left: 2)  // ╸
        case 0x2579: return LineMask(up: 2)    // ╹
        case 0x257A: return LineMask(right: 2) // ╺
        case 0x257B: return LineMask(down: 2)  // ╻
        default: return nil
        }
    }
}
