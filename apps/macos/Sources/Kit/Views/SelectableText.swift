import AppKit
import SwiftUI

/// Selectable Markdown text drawn by an `NSTextField` Kit owns.
///
/// SwiftUI's own selectable text is an `AppKitTextInteractionView` on newer
/// SDKs, which exposes no text view at all: link hover, link menus, comment
/// marks and find all read the text view's layout. Drawing the text ourselves
/// keeps that, and keeps it the same whatever SwiftUI does next.
struct SelectableText: NSViewRepresentable {
    let value: AttributedString
    /// The text's colour and font. Callers resolve them, since a SwiftUI
    /// `Font` can't be read back once it is in the environment.
    var color: NSColor
    var font: NSFont
    /// The font of runs marked as inline code; mono 12 by default.
    var codeFont: NSFont? = nil
    /// Extra space between lines, as SwiftUI's `lineSpacing` gives.
    var lineSpacing: CGFloat = 0
    var alignment: NSTextAlignment = .natural
    /// Shows one line, ending in an ellipsis where it doesn't fit.
    var singleLine = false

    /// The field: one that opens a clicked link with the environment's
    /// `openURL`, as SwiftUI's `Text` does, so Kit opens it in a tab, by
    /// session, or as a ⌘-click says. AppKit's field editor asks its
    /// delegate, the field, to follow a clicked link, and opens it with the
    /// system's handler when the field doesn't, which knows no `kit-file:`
    /// or session link.
    final class Field: NSTextField {
        /// What a clicked link opens with; nil leaves it to AppKit.
        var openLink: (@MainActor (URL) -> Void)?

        /// Follows the link clicked in the field editor: true when the field
        /// opened it, so the editor doesn't.
        @objc(textView:clickedOnLink:atIndex:)
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let openLink, let url = Self.url(link) else { return false }
            openLink(url)
            return true
        }

        private static func url(_ link: Any) -> URL? {
            switch link {
            case let url as URL: url
            case let string as String: URL(string: string)
            default: nil
            }
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field(labelWithAttributedString: NSAttributedString())
        field.isSelectable = true
        field.isEditable = false
        field.allowsEditingTextAttributes = true
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    /// What the last measurement was for, so a layout pass at the same width
    /// doesn't lay the text out again.
    final class Coordinator {
        var width: CGFloat = -1
        var length: Int = -1
        var height: CGFloat = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateNSView(_ field: Field, context: Context) {
        let open = context.environment.openURL
        field.openLink = { open($0) }
        field.maximumNumberOfLines = singleLine ? 1 : 0
        field.lineBreakMode = singleLine ? .byTruncatingTail : .byWordWrapping
        field.attributedStringValue = Self.attributedString(
            value, color: color, font: font,
            codeFont: codeFont ?? Typography.shared.font(size: 12, weight: .regular, mono: true),
            lineSpacing: lineSpacing, alignment: alignment,
            lineBreakMode: singleLine ? .byTruncatingTail : .byWordWrapping)
        context.coordinator.width = -1
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize? {
        // Offered no width, such as by a table sizing its columns, the text
        // is as wide as it is unwrapped.
        guard let width = proposal.width else {
            let size = nsView.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude,
                                                               height: .greatestFiniteMagnitude)) ?? .zero
            return CGSize(width: ceil(size.width), height: ceil(size.height))
        }
        guard width > 0 else { return nil }
        let length = nsView.attributedStringValue.length
        let measured = context.coordinator
        if measured.width != width || measured.length != length {
            measured.height = ceil(nsView.cell?.cellSize(
                forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0)
            measured.width = width
            measured.length = length
        }
        return CGSize(width: width, height: measured.height)
    }

    /// `value` as AppKit text: the font and colour on every run, then inline
    /// code's font, strong, emphasised and struck text, and the colours,
    /// links and underlines the runs carry.
    static func attributedString(_ value: AttributedString, color: NSColor, font: NSFont, codeFont: NSFont,
                                 lineSpacing: CGFloat = 0, alignment: NSTextAlignment = .natural,
                                 lineBreakMode: NSLineBreakMode = .byWordWrapping) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.alignment = alignment
        paragraph.lineBreakMode = lineBreakMode
        for run in value.runs {
            let intent = run.inlinePresentationIntent ?? []
            var runFont = intent.contains(.code) ? codeFont : font
            // A family without the face keeps the one it has.
            if intent.contains(.stronglyEmphasized) {
                runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask)
            }
            if intent.contains(.emphasized) {
                runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask)
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: runFont,
                .foregroundColor: color,
                .paragraphStyle: paragraph
            ]
            if let runColor = run.foregroundColor {
                attributes[.foregroundColor] = NSColor(runColor)
            }
            if let runColor = run.backgroundColor {
                attributes[.backgroundColor] = NSColor(runColor)
            }
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link {
                attributes[.link] = link
            }
            if run.underlineStyle != nil {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if let runColor = run.underlineColor {
                attributes[.underlineColor] = runColor
            }
            text.append(NSAttributedString(string: String(value[run.range].characters), attributes: attributes))
        }
        return text
    }
}

/// A Markdown text style set from outside, standing in for a parent's
/// `.italic` and `.foregroundStyle`, which `SelectableText` can't read back.
struct MarkdownTextStyle {
    var italic = false
    var color: NSColor?
}

extension EnvironmentValues {
    @Entry var markdownTextStyle: MarkdownTextStyle? = nil
}
