import AppKit
import SwiftUI

/// Read-only, selectable code, laid out by a TextKit 1 text view.
///
/// SwiftUI's `Text` measures and draws through `NSStringDrawing`, whose cost
/// grows with the square of a text's line count, and lays the text out again
/// whenever its colours change. Here the
/// code is laid out once, in time linear in its length. Its colours (the
/// base colour, syntax colours, find marks) are temporary attributes, drawn
/// over the kept layout, so a theme change or highlighting that arrives late
/// never lays it out again.
///
/// It sizes as `Text` does: to its lines when offered no width, as in a
/// horizontal scroll view, and wrapped at the width it's offered otherwise.
/// It reads to accessibility as `Text` does, as static text with the same
/// text-range attributes, and isn't a stop in the key view loop.
///
/// With a `continuationIndent`, a wrapped line continues under its own
/// leading indentation plus that many columns, so the rest of a line
/// doesn't read as a line of its own. The text itself is unchanged.
///
/// With a `lineHeight`, each laid-out line is that tall, at least as tall
/// as the font's own line, with its text centred in it.
struct CodeTextView: NSViewRepresentable {
    /// One range's colours, drawn over the laid-out code.
    struct Overlay: Equatable {
        var range: NSRange
        var foreground: NSColor?
        var background: NSColor?
    }

    let source: String
    let font: NSFont
    /// The colour of code no overlay colours.
    let color: NSColor
    /// Later overlays draw over earlier ones.
    var overlays: [Overlay] = []
    /// Columns past a line's indentation that its wrapped rest starts at;
    /// nil wraps it at the leading edge, as `Text` does.
    var continuationIndent: Int? = nil
    /// The height of each laid-out line; nil for the font's own.
    var lineHeight: CGFloat? = nil

    func makeNSView(context: Context) -> CodeNSTextView { CodeNSTextView() }

    func updateNSView(_ view: CodeNSTextView, context: Context) {
        view.show(source, font: font, continuationIndent: continuationIndent, lineHeight: lineHeight)
        view.paint(color: color, overlays: overlays)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: CodeNSTextView, context: Context) -> CGSize? {
        view.size(fitting: proposal.width)
    }
}

/// The text view behind `CodeTextView`.
final class CodeNSTextView: NSTextView {
    private var shown: (source: String, font: NSFont, continuationIndent: Int?, lineHeight: CGFloat?)?
    private var painted: (color: NSColor, overlays: [CodeTextView.Overlay])?
    /// The width the text is laid out at; unbounded for unwrapped lines.
    private var layoutWidth = CGFloat.greatestFiniteMagnitude
    /// The text's size at the recent widths it was laid out at, so SwiftUI's
    /// repeated sizing doesn't lay it out again.
    private var sizes: [CGFloat: CGSize] = [:]
    /// How many widths `sizes` keeps besides the unwrapped one, so resizing
    /// a window doesn't keep every width it passed through.
    private static let sizeLimit = 4

    init() {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        manager.allowsNonContiguousLayout = false
        manager.backgroundLayoutEnabled = false
        let container = HangingTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                          height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        super.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        isRichText = false
        importsGraphics = false
        allowsUndo = false
        usesFontPanel = false
        usesFindBar = false
        isAutomaticLinkDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        enabledTextCheckingTypes = 0
        drawsBackground = false
        // Kit's themes resolve the colours for light and dark already.
        usesAdaptiveColorMappingForDarkAppearance = false
        textContainerInset = .zero
        isHorizontallyResizable = false
        isVerticallyResizable = false
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `source` in `font`, laying it out again only when it, the font,
    /// the continuation indent or the line height changed.
    func show(_ source: String, font: NSFont, continuationIndent: Int? = nil, lineHeight: CGFloat? = nil) {
        if let shown, shown.source == source, shown.font == font, shown.continuationIndent == continuationIndent,
           shown.lineHeight == lineHeight { return }
        let sameSource = shown?.source == source
        let selection = selectedRange()
        shown = (source, font, continuationIndent, lineHeight)
        sizes = [:]
        (textContainer as? HangingTextContainer)?.hang(source, font: font, extraColumns: continuationIndent)
        var attributes: [NSAttributedString.Key: Any] = [.font: font]
        if let lineHeight, let natural = layoutManager?.defaultLineHeight(for: font) {
            let height = max(lineHeight, ceil(natural))
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = height
            style.maximumLineHeight = height
            attributes[.paragraphStyle] = style
            // The extra height goes above the text; raise it to the middle.
            attributes[.baselineOffset] = (height - natural) / 2
        }
        // The line after a final line break takes its height from the typing attributes.
        typingAttributes = attributes
        textStorage?.setAttributedString(NSAttributedString(string: source, attributes: attributes))
        // The new text needs its colours again.
        painted = nil
        // New code's selection starts before it, where VoiceOver's cursor
        // starts reading, as `Text`'s does; the same code in another font
        // keeps its selection.
        setSelectedRange(sameSource ? selection : NSRange(location: 0, length: 0))
        invalidateIntrinsicContentSize()
    }

    /// Colours the code without laying it out again.
    func paint(color: NSColor, overlays: [CodeTextView.Overlay]) {
        if let painted, painted.color == color, painted.overlays == overlays { return }
        painted = (color, overlays)
        guard let manager = layoutManager, let length = textStorage?.length, length > 0 else { return }
        let whole = NSRange(location: 0, length: length)
        manager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: whole)
        manager.setTemporaryAttributes([.foregroundColor: color], forCharacterRange: whole)
        for overlay in overlays where overlay.range.location >= 0 && NSMaxRange(overlay.range) <= length {
            var attributes: [NSAttributedString.Key: Any] = [:]
            if let foreground = overlay.foreground { attributes[.foregroundColor] = foreground }
            if let background = overlay.background { attributes[.backgroundColor] = background }
            manager.addTemporaryAttributes(attributes, forCharacterRange: overlay.range)
        }
    }

    /// The laid-out text's size when offered `width`: its lines unwrapped
    /// for no width, and wrapped at `width` otherwise, as `Text` sizes.
    func size(fitting width: CGFloat?) -> CGSize {
        guard let width, width.isFinite, width < naturalWidth else { return size(at: .greatestFiniteMagnitude) }
        return size(at: max(1, width))
    }

    /// Wraps at the width SwiftUI places the view at, when it's narrower
    /// than its lines.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // A text view resizes itself as its container changes; only
        // SwiftUI's placement, at a real width, decides where code wraps.
        guard !relayingOut, newSize.width > 0 else { return }
        relayout(at: newSize.width < naturalWidth ? newSize.width : .greatestFiniteMagnitude)
    }

    /// The widest line, unwrapped.
    private var naturalWidth: CGFloat { size(at: .greatestFiniteMagnitude).width }

    private func size(at width: CGFloat) -> CGSize {
        if let size = sizes[width] { return size }
        relayout(at: width)
        guard let manager = layoutManager, let container = textContainer else { return .zero }
        manager.ensureLayout(for: container)
        // The extra line after a final line break is as tall as a line but
        // as wide as the container; only the lines' widths count.
        var widest: CGFloat = 0
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { _, used, _, _, _ in
            // A continuation line starts at its indent.
            widest = max(widest, used.maxX)
        }
        let rect = manager.usedRect(for: container)
        // Hung code takes the whole width it wraps at: at a narrower one its
        // continuations, at most half the width in, could wrap differently.
        let hangs = (textContainer as? HangingTextContainer)?.hangs == true
        let size = CGSize(width: hangs && width < .greatestFiniteMagnitude ? width : ceil(widest), height: ceil(rect.height))
        if sizes.count > Self.sizeLimit {
            sizes = sizes.filter { $0.key == .greatestFiniteMagnitude }
        }
        sizes[width] = size
        restoreShownWidth()
        return size
    }

    /// Lays the text out again at the width it's shown at, after SwiftUI
    /// measured it at another.
    private func restoreShownWidth() {
        guard frame.width > 0, let natural = sizes[.greatestFiniteMagnitude]?.width else { return }
        relayout(at: frame.width < natural ? frame.width : .greatestFiniteMagnitude)
    }

    private var relayingOut = false

    private func relayout(at width: CGFloat) {
        guard abs(layoutWidth - width) > 0.5, let container = textContainer else { return }
        layoutWidth = width
        relayingOut = true
        defer { relayingOut = false }
        container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }

    // Selectable text in SwiftUI isn't a stop in the key view loop.
    override var canBecomeKeyView: Bool { false }

    // Enabled, as `Text` reads.
    override func isAccessibilityEnabled() -> Bool { true }

    // Read as SwiftUI's selectable `Text` reads: static text, not a text
    // entry area, with the same text-range attributes.
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityRoleDescription() -> String? {
        NSAccessibility.Role.staticText.description(with: nil)
    }

    // Like `Text`, it can't take keyboard focus from an accessibility
    // client, so moving VoiceOver's cursor over code doesn't focus it.
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        selector == #selector(NSView.setAccessibilityFocused(_:)) ? false : super.isAccessibilitySelectorAllowed(selector)
    }

    // The colours are painted, not in the text; give them to accessibility
    // clients as the text's own colours were.
    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard let base = super.accessibilityAttributedString(for: range), let manager = layoutManager else { return nil }
        let result = NSMutableAttributedString(attributedString: base)
        var index = range.location
        while index < NSMaxRange(range) {
            var run = NSRange()
            let attributes = manager.temporaryAttributes(atCharacterIndex: index, longestEffectiveRange: &run, in: range)
            let local = NSRange(location: run.location - range.location, length: run.length)
            if let color = attributes[.foregroundColor] as? NSColor {
                result.addAttribute(.accessibilityForegroundColor, value: color.cgColor, range: local)
            }
            if let color = attributes[.backgroundColor] as? NSColor {
                result.addAttribute(.accessibilityBackgroundColor, value: color.cgColor, range: local)
            }
            index = max(NSMaxRange(run), index + 1)
        }
        return result
    }
}

/// The text container behind `CodeNSTextView`. When the code hangs, it
/// starts each wrapped line's continuation under the line's leading
/// indentation plus a few columns, moving the line fragment rather than
/// adding a paragraph style to the text.
final class HangingTextContainer: NSTextContainer {
    /// Where each line starts, in UTF-16 offsets, ascending, and how far its
    /// continuation lines are indented.
    private var lines: [(start: Int, indent: CGFloat)] = []
    /// The code's length, past which no fragment continues a line.
    private var length = 0
    /// The width of a column in the code's font.
    private var column: CGFloat = 0

    /// Hangs the continuation lines of `source`, shown in `font`, under each
    /// line's indentation plus `extraColumns`; nil doesn't hang them.
    func hang(_ source: String, font: NSFont, extraColumns: Int?) {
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
    func continuationIndent(at index: Int, width: CGFloat) -> CGFloat? {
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

    override var isSimpleRectangularTextContainer: Bool { !hangs && super.isSimpleRectangularTextContainer }

    /// Whether wrapped lines continue under their indentation.
    var hangs: Bool { !lines.isEmpty }

    override func lineFragmentRect(forProposedRect proposedRect: NSRect, at characterIndex: Int,
                                   writingDirection baseWritingDirection: NSWritingDirection,
                                   remaining remainingRect: UnsafeMutablePointer<NSRect>?) -> NSRect {
        var rect = super.lineFragmentRect(forProposedRect: proposedRect, at: characterIndex,
                                          writingDirection: baseWritingDirection, remaining: remainingRect)
        if let indent = continuationIndent(at: characterIndex, width: size.width), indent > 0 {
            rect.origin.x += indent
            rect.size.width = max(0, rect.size.width - indent)
        }
        return rect
    }
}
