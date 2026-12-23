import CoreGraphics
import CoreText
import Foundation
import GhosttyVt

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
}

func line(_ cells: [TerminalGrid.Cell]) -> String { cells.map(\.text).joined() }

// Log lines may use bare LF, while this terminal needs a carriage return
// as well. This fixture-only adapter carries the previous byte across chunks.
struct FixtureLineEndings {
    private var afterCR = false

    mutating func adapt(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var output: [UInt8] = []
        for byte in bytes {
            if byte == 0x0A, !afterCR { output.append(0x0D) }
            output.append(byte)
            afterCR = byte == 0x0D
        }
        return output
    }
}

// Exercise every split, including mid-UTF-8, mid-SGR, and between CR and LF.
let bytes = Array("start\n0%\r42%\r\n\u{1B}[38;2;20;168;95mé\u{1B}[48;2;10;40;80m \u{1B}[0m".utf8)
for split in 0...bytes.count {
    var endings = FixtureLineEndings()
    let first = endings.adapt(bytes[..<split])
    let second = endings.adapt(bytes[split...])
    require(first + second == Array("start\r\n".utf8) + bytes[6...], "split \(split): line endings")
    let grid = try TerminalGrid(columns: 12, lines: 4)
    grid.display(first)
    grid.display(second)
    let frame = try grid.snapshot()
    require(frame.map(line) == ["start", "42%", "é ", ""], "split \(split): terminal text")
    require(frame[2][0].foreground?.r == 20 && frame[2][0].foreground?.g == 168
            && frame[2][0].foreground?.b == 95, "split \(split): SGR foreground")
    require(frame[2][1].background?.b == 80 && frame[2][2].background == nil, "split \(split): SGR background/reset")
}

let grid = try TerminalGrid(columns: 12, lines: 4)
grid.display(Array("old\r\nline 1\r\nline 2\r\nline 3\r\nline 4".utf8))
grid.scroll(to: GHOSTTY_SCROLL_VIEWPORT_TOP)
let earlier = try grid.snapshot()
require(earlier.map(line) == ["old", "line 1", "line 2", "line 3"], "scrollback top")
grid.scroll(to: GHOSTTY_SCROLL_VIEWPORT_BOTTOM)
let latest = try grid.snapshot()
require(latest.map(line) == ["line 1", "line 2", "line 3", "line 4"], "scrollback bottom")

// Pixel check for Kit-owned painting: one blank cell uses the chosen pane
// color; the adjacent blank cell uses the explicit ANSI background.
let painted = try TerminalGrid(columns: 3, lines: 1)
painted.display(Array(" \u{1B}[48;2;10;40;80m \u{1B}[0mM".utf8))
let drawing = GridDrawing(font: CTFontCreateWithName("Menlo" as CFString, 12, nil),
                          text: CGColor(gray: 1, alpha: 1),
                          background: CGColor(srgbRed: 32.0 / 255, green: 64.0 / 255, blue: 96.0 / 255, alpha: 1),
                          cellSize: CGSize(width: 10, height: 16))
let rgba = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
let context = CGContext(data: nil, width: 30, height: 16, bitsPerComponent: 8, bytesPerRow: 120,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: rgba)!
drawing.draw(try painted.snapshot(), in: context, size: CGSize(width: 30, height: 16))
let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
require(Array(UnsafeBufferPointer(start: pixels, count: 4)) == [32, 64, 96, 255], "Kit pane color")
require(Array(UnsafeBufferPointer(start: pixels + 40, count: 4)) == [10, 40, 80, 255], "ANSI cell color")
let hasGlyph = (0..<16).contains { y in (20..<30).contains { x in pixels[y * 120 + 4 * x] > 96 } }
require(hasGlyph, "Core Text glyph uses the host foreground")
print("Task terminal fixture passed: split UTF-8 and SGR, redraws, scrollback, offscreen pixels")
