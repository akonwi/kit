import KitConversationUI
import SwiftUI
import UIKit

/// Lines of code, laid out by a TextKit 1 text view. It is as wide as its
/// longest line when offered no width, as in a horizontal scroll view, and
/// wraps at the width it's offered otherwise, where a wrapped line goes on
/// two columns past its own indentation. Touches pass through to its card.
struct CodeText: UIViewRepresentable {
    let lines: [AttributedString]
    /// The color of text that has none of its own.
    var tone: Color = Theme.text
    var lineHeight: CGFloat = 18
    /// Whether each line starts with a diff's sign, before its indentation.
    var signed = false

    func makeUIView(context: Context) -> CodeTextView { CodeTextView() }

    func updateUIView(_ view: CodeTextView, context: Context) {
        view.show(lines, tone: tone, lineHeight: lineHeight, signed: signed)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: CodeTextView, context: Context) -> CGSize? {
        view.size(fitting: proposal.width)
    }
}

/// The text view behind `CodeText`.
final class CodeTextView: UITextView {
    static let codeFont = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let unbounded = CGFloat.greatestFiniteMagnitude
    private var shown: (lines: [AttributedString], tone: Color, lineHeight: CGFloat, signed: Bool)?
    /// The text's size at the widths it was asked about, until it changes.
    private var sizes: [CGFloat: CGSize] = [:]

    init() {
        let storage = NSTextStorage(), manager = NSLayoutManager()
        manager.allowsNonContiguousLayout = false
        let container = HangingTextContainer(size: CGSize(width: Self.unbounded, height: Self.unbounded))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        super.init(frame: .zero, textContainer: container)
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        isEditable = false
        isSelectable = false
        isScrollEnabled = false
        isUserInteractionEnabled = false
        backgroundColor = .clear
        textContainerInset = .zero
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ lines: [AttributedString], tone: Color, lineHeight: CGFloat, signed: Bool = false) {
        if let shown, shown.lines == lines, shown.tone == tone, shown.lineHeight == lineHeight,
           shown.signed == signed { return }
        shown = (lines, tone, lineHeight, signed)
        sizes = [:]
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        let text = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            if index > 0 { text.append(NSAttributedString(string: "\n")) }
            for run in line.runs {
                var attributes: [NSAttributedString.Key: Any] = [:]
                if let color = run.foregroundColor { attributes[.foregroundColor] = UIColor(color) }
                if let color = run.backgroundColor { attributes[.backgroundColor] = UIColor(color) }
                text.append(NSAttributedString(string: String(line[run.range].characters), attributes: attributes))
            }
        }
        // An empty line alone is still a line tall.
        if text.length == 0 { text.append(NSAttributedString(string: " ")) }
        let whole = NSRange(location: 0, length: text.length)
        text.addAttributes([
            .font: Self.codeFont, .paragraphStyle: style,
            // A line's extra height goes above its text; raise it to the middle.
            .baselineOffset: (lineHeight - Self.codeFont.lineHeight) / 2
        ], range: whole)
        text.enumerateAttribute(.foregroundColor, in: whole) { color, range, _ in
            if color == nil { text.addAttribute(.foregroundColor, value: UIColor(tone), range: range) }
        }
        (textContainer as? HangingTextContainer)?.hang(text.string, font: Self.codeFont, extraColumns: 2, signed: signed)
        textStorage.setAttributedString(text)
        accessibilityLabel = text.string
        invalidateIntrinsicContentSize()
    }

    /// The size of its lines unwrapped, or wrapped at `width` when that's
    /// narrower.
    func size(fitting width: CGFloat?) -> CGSize {
        let natural = size(at: Self.unbounded)
        guard let width, width < natural.width else { return natural }
        return CGSize(width: width, height: size(at: max(1, width)).height)
    }

    override func layoutSubviews() {
        layOut(at: shownWidth)
        super.layoutSubviews()
    }

    // The label reads the code; a value would read it twice.
    override var accessibilityValue: String? { get { nil } set {} }

    private var shownWidth: CGFloat {
        bounds.width > 0 && bounds.width < size(at: Self.unbounded).width ? bounds.width : Self.unbounded
    }

    private func size(at width: CGFloat) -> CGSize {
        if let size = sizes[width] { return size }
        let before = textContainer.size.width
        layOut(at: width)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let size = CGSize(width: ceil(used.maxX), height: ceil(used.height))
        sizes[width] = size
        layOut(at: before)
        return size
    }

    private func layOut(at width: CGFloat) {
        guard textContainer.size.width != width else { return }
        textContainer.size = CGSize(width: width, height: Self.unbounded)
    }
}
