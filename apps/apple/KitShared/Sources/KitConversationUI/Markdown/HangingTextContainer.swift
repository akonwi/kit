#if os(macOS)
import AppKit
public typealias PlatformFont = NSFont
#else
import UIKit
public typealias PlatformFont = UIFont
#endif

/// The text container both apps lay code out in. When the code hangs, it
/// starts each wrapped line's continuation under the line's leading
/// indentation plus a few columns, moving the line fragment rather than
/// adding a paragraph style to the text.
public final class HangingTextContainer: NSTextContainer {
    /// Where each line starts, in UTF-16 offsets, ascending, and how far its
    /// continuation lines are indented.
    private var lines: [(start: Int, indent: CGFloat)] = []
    /// The code's length, past which no fragment continues a line.
    private var length = 0
    /// The width of a column in the code's font.
    private var column: CGFloat = 0

    /// Hangs the continuation lines of `source`, shown in `font`, under each
    /// line's indentation plus `extraColumns`; nil doesn't hang them. The
    /// first column of `signed` code holds a diff's sign, not its text.
    public func hang(_ source: String, font: PlatformFont, extraColumns: Int?, signed: Bool = false) {
        lines = []
        length = (source as NSString).length
        guard let extraColumns else { return }
        column = NSAttributedString(string: " ", attributes: [.font: font]).size().width
        // Tabs reach the default paragraph style's stops, as the text view
        // draws them.
        let tabInterval = NSParagraphStyle.default.tabStops.first?.location ?? 28
        let text = source as NSString
        text.enumerateSubstrings(in: NSRange(location: 0, length: length), options: [.byParagraphs, .substringNotRequired]) { _, range, _, _ in
            var indent: CGFloat = 0
            var index = range.location
            if signed, index < NSMaxRange(range) {
                indent = self.column
                index += 1
            }
            while index < NSMaxRange(range) {
                let character = text.character(at: index)
                if character == 0x20 {
                    indent += self.column
                } else if character == 0x09 {
                    indent = (floor(indent / tabInterval) + 1) * tabInterval
                } else {
                    break
                }
                index += 1
            }
            self.lines.append((range.location, indent + CGFloat(extraColumns) * self.column))
        }
    }

    /// How far the line fragment starting at `index` is indented, at most
    /// half of `width` so deep code keeps room for its text; nil for a
    /// line's first fragment.
    public func continuationIndent(at index: Int, width: CGFloat) -> CGFloat? {
        guard index < length, let line = line(containing: index), line.start < index else { return nil }
        let limit = max(0, floor(width / 2 / column)) * column
        return min(line.indent, limit)
    }

    /// The line holding the character at `index`, found by bisection.
    private func line(containing index: Int) -> (start: Int, indent: CGFloat)? {
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].start <= index { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? lines[low - 1] : nil
    }

    public override var isSimpleRectangularTextContainer: Bool { !hangs && super.isSimpleRectangularTextContainer }

    /// Whether wrapped lines continue under their indentation.
    public var hangs: Bool { !lines.isEmpty }

    public override func lineFragmentRect(forProposedRect proposedRect: CGRect, at characterIndex: Int,
                                   writingDirection baseWritingDirection: NSWritingDirection,
                                   remaining remainingRect: UnsafeMutablePointer<CGRect>?) -> CGRect {
        var rect = super.lineFragmentRect(forProposedRect: proposedRect, at: characterIndex,
                                          writingDirection: baseWritingDirection, remaining: remainingRect)
        if let indent = continuationIndent(at: characterIndex, width: size.width), indent > 0 {
            rect.origin.x += indent
            rect.size.width = max(0, rect.size.width - indent)
        }
        return rect
    }
}
