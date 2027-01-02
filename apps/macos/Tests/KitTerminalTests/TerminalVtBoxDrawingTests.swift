import CoreGraphics
import Foundation
import Testing
@testable import KitTerminal

struct TerminalVtBoxDrawingTests {
    @Test func adjacentHalfBlocksHaveNoHorizontalOrVerticalSeam() throws {
        let width = 20
        let height = 16
        let bytesPerRow = width * 4
        let rgba = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: rgba
        ))

        let bg = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        let fg = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        context.setFillColor(bg)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Draw two adjacent lower half-blocks spanning x = 0...20.
        #expect(TerminalVtBoxDrawing.draw(text: "▄", in: CGRect(x: 0, y: 0, width: 10, height: 16), color: fg, context: context, scale: 1))
        #expect(TerminalVtBoxDrawing.draw(text: "▄", in: CGRect(x: 10, y: 0, width: 10, height: 16), color: fg, context: context, scale: 1))

        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        // Lower half (rows 0...7 in CG bottom-up coordinates): every single pixel across both cells must be red (no seam at x=9/10).
        for y in 0..<8 {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                #expect(pixels[offset] == 255, "red missing at (\(x), \(y))")
            }
        }
        // Upper half must stay black.
        for y in 8..<height {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                #expect(pixels[offset] == 0, "unexpected red at (\(x), \(y))")
            }
        }
    }

    @Test func regularTextIsNotIntercepted() throws {
        let context = try #require(CGContext(
            data: nil,
            width: 10,
            height: 16,
            bitsPerComponent: 8,
            bytesPerRow: 40,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        let fg = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        #expect(!TerminalVtBoxDrawing.draw(text: "A", in: CGRect(x: 0, y: 0, width: 10, height: 16), color: fg, context: context, scale: 1))
    }
}
