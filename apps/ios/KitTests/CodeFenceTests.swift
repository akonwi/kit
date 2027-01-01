import KitConversationUI
import SwiftUI
import Testing
import UIKit
@testable import Kit

/// A Markdown fence's card: a header with Wrap, and no language name, over
/// code that wraps until the reader turns Wrap off.
@MainActor struct CodeFenceTests {
    static let long = "    let sessions = try await client.sessions(matching: query, limit: 50)"

    /// A header, 8 pt around two 18 pt lines, and 6 pt under them. A Mermaid
    /// fence still streaming, shown as its source, is as tall.
    @Test func aFenceIsItsHeaderAndItsCode() {
        let code = "let a = 1\nlet b = 2\n"
        #expect(height(MarkdownBlocks(source: "```swift\n\(code)```")) == CGFloat(44 + 16 + 36 + 6))
        #expect(height(MarkdownBlocks(source: "```mermaid\n\(code)")) == CGFloat(44 + 16 + 36 + 6))
        // A tool's output doesn't offer Wrap, so it has no header.
        #expect(height(CodeBlock(language: "", source: code)) == CGFloat(6 + 16 + 36 + 6))
    }

    /// A card's header is there only for a label or a control, such as a
    /// diagram's open button.
    @Test func aCardKeepsItsHeaderOnlyForALabelOrAControl() {
        let body = { Color.clear.frame(height: 10) }
        let control = { Color.clear.frame(width: 32, height: 24) }
        #expect(height(FenceCard(label: "", copy: "", content: body)) == 22)
        #expect(height(FenceCard(label: "", copy: "", accessory: control, content: body)) == 60)
        #expect(height(FenceCard(label: "Routes", copy: "", accessory: control, content: body)) == 60)
    }

    /// A long line wraps in the card until the reader turns Wrap off. A tree
    /// keeps its columns until they turn it on.
    @Test func linesWrapUntilTheReaderTurnsItOff() {
        let state = FenceWrapState()
        func fence(_ source: String) -> CGFloat {
            height(MarkdownBlocks(source: "```\n\(source)\n```").environment(\.fenceWrap, FenceWrapScope(state: state, id: "m")))
        }
        func choose(_ wraps: Bool, _ source: String) {
            state.set(wraps, for: FenceWrapCard(position: "/0", language: "", source: source + "\n"), in: "m")
        }
        let oneLine: CGFloat = 44 + 16 + 18 + 6
        #expect(fence(Self.long) == oneLine + 36)
        choose(false, Self.long)
        #expect(fence(Self.long) == oneLine)
        let tree = "└── " + Self.long
        #expect(fence(tree) == oneLine)
        choose(true, tree)
        #expect(fence(tree) > oneLine)
    }

    /// A wrapped line goes on two columns past its own indentation, which a
    /// diff's sign comes before, and keeps every character.
    @Test(arguments: [(sign: "", columns: [0, 6, 6]), (sign: "+", columns: [0, 7, 7])] as [(sign: String, columns: [CGFloat])])
    func wrappedLinesHangUnderTheirIndentation(_ line: (sign: String, columns: [CGFloat])) {
        let view = CodeTextView()
        view.show([AttributedString(line.sign + Self.long)], tone: .primary, lineHeight: 18, signed: !line.sign.isEmpty)
        let size = view.size(fitting: 320)
        view.frame = CGRect(origin: .zero, size: size)
        view.layoutIfNeeded()
        let column = NSAttributedString(string: " ", attributes: [.font: CodeTextView.codeFont]).size().width
        var starts: [CGFloat] = []
        view.layoutManager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: view.layoutManager.numberOfGlyphs)) { _, used, _, _, _ in
            starts.append((used.minX / column).rounded())
        }
        #expect(starts == line.columns)
        #expect(size == CGSize(width: 320, height: 54))
        #expect(view.text == line.sign + Self.long)
    }

    /// Headings are muted and only changes are filled, whatever their text
    /// starts with.
    @Test func aDiffsLinesAreWhatTheReferenceReads() {
        let source = "--- a/x.sql\n+++ b/x.sql\n@@ -1,2 +1,2 @@\n keep\n--- old comment\n+-- new comment\n"
        let lines = CodeColoring.diff(source, texts: CodeColoring.lines(source, spans: []))
        #expect(lines.map(\.muted) == [true, true, true, false, false, false])
        #expect(lines.map(\.fill) == [.none, .none, .none, .none, .removed, .added])
        #expect(lines.map { String($0.text.characters) } == source.split(separator: "\n").map(String.init))
    }

    /// A diff's fills cross the card, under 6 pt and its header.
    @Test func aDiffFenceFillsItsLines() async throws {
        let fence = MarkdownBlocks(source: "```diff\n-request.cursor = nil\n+request.cursor = last\n```")
        #expect(height(fence) == CGFloat(44 + 12 + 40 + 6))
        let image = try await AskRowLayoutTests.render(fence.frame(width: 353), size: CGSize(width: 353, height: 300))
        // Down the leading padding left of the code.
        let rows = Self.colors(image, x: 4)
        let removed = try #require(rows.firstIndex(of: Self.rgb(Theme.diffRemoved)))
        let added = try #require(rows.firstIndex(of: Self.rgb(Theme.diffAdded)))
        #expect(added - removed == 40)
    }

    private func height(_ view: some View) -> CGFloat {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 353, height: CGFloat.greatestFiniteMagnitude)).height.rounded()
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
