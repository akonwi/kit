import SwiftUI
import Testing
import UIKit
@testable import Kit

/// A Markdown fence shows only its code: its language colors it and fills a
/// diff, but no caption sits above it, as with Mermaid and figure sources.
@MainActor struct CodeFenceTests {
    /// A fence is the card of its code alone: as tall as a tool's
    /// unlabeled output card, and shorter than a card with a caption. A
    /// Mermaid fence still streaming, shown as its source, is no taller.
    @Test func aFenceIsAsTallAsItsCode() {
        let code = "let a = 1\nlet b = 2\n"
        let fence = height(MarkdownBlocks(source: "```swift\n\(code)```"))
        let unlabeled = height(CodeBlock(language: "", source: code))
        #expect(fence == unlabeled)
        #expect(fence < height(CodeBlock(language: "swift", source: code)))
        #expect(height(MarkdownBlocks(source: "```mermaid\n\(code)")) == unlabeled)
    }

    /// A card's header row is there only for a label or a control, such as
    /// a diagram's open button: 6 pt around a 10 pt body, and a 32 pt row
    /// for a 24 pt control, with or without a label beside it.
    @Test func aCardKeepsItsHeaderRowOnlyForALabelOrAControl() {
        let body = { Color.clear.frame(height: 10) }
        let control = { Color.clear.frame(width: 32, height: 24) }
        #expect(height(FenceCard(label: "", copy: "", content: body)) == 22)
        #expect(height(FenceCard(label: "", copy: "", accessory: control, content: body)) == 54)
        #expect(height(FenceCard(label: "Routes", copy: "", accessory: control, content: body)) == 54)
    }

    /// A diff fence fills its lines from the card's top padding down, where
    /// a caption would otherwise sit.
    @Test func aDiffFenceFillsItsLinesFromTheTop() async throws {
        let fence = MarkdownBlocks(source: "```diff\n-request.cursor = nil\n+request.cursor = last\n```")
        let line = (height(fence) - 12) / 2
        let image = try await AskRowLayoutTests.render(fence.frame(width: 353), size: CGSize(width: 353, height: 300))
        // The card's top edge, down the leading padding left of the code.
        let rows = Self.colors(image, x: 4)
        let top = CGFloat(try #require(rows.firstIndex { $0 != 0xFFFFFF })) / 2
        #expect(rows[Int((top + 6 + line / 2) * 2)] == Self.rgb(Theme.diffRemoved))
        #expect(rows[Int((top + 6 + line * 1.5) * 2)] == Self.rgb(Theme.diffAdded))
    }

    private func height(_ view: some View) -> CGFloat {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 353, height: CGFloat.greatestFiniteMagnitude)).height
    }

    /// The RGB of `color` in light mode.
    static func rgb(_ color: Color) -> UInt32 {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
            .getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return [red, green, blue].reduce(0) { $0 << 8 | UInt32(($1 * 255).rounded()) }
    }

    /// The RGB of each pixel row of `image`, top to bottom, `x` points from
    /// its left.
    static func colors(_ image: UIImage, x: CGFloat) -> [UInt32] {
        guard let cg = image.cgImage else { return [] }
        let width = cg.width, height = cg.height, column = Int(x * CGFloat(width) / image.size.width)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (0..<height).map { row in
            let i = (row * width + column) * 4
            return UInt32(pixels[i]) << 16 | UInt32(pixels[i + 1]) << 8 | UInt32(pixels[i + 2])
        }
    }
}
