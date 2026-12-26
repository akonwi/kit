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

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithAttributedString: NSAttributedString())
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

    func updateNSView(_ field: NSTextField, context: Context) {
        field.attributedStringValue = Self.attributedString(
            value, color: color, font: font,
            codeFont: codeFont ?? Typography.shared.font(size: 12, weight: .regular, mono: true),
            lineSpacing: lineSpacing, alignment: alignment)
        context.coordinator.width = -1
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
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
    /// code's font and the colours, links and underlines the runs carry.
    static func attributedString(_ value: AttributedString, color: NSColor, font: NSFont, codeFont: NSFont,
                                 lineSpacing: CGFloat = 0, alignment: NSTextAlignment = .natural) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.alignment = alignment
        for run in value.runs {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: run.inlinePresentationIntent?.contains(.code) == true ? codeFont : font,
                .foregroundColor: color,
                .paragraphStyle: paragraph
            ]
            if let runColor = run.foregroundColor {
                attributes[.foregroundColor] = NSColor(runColor)
            }
            if let runColor = run.backgroundColor {
                attributes[.backgroundColor] = NSColor(runColor)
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
/// `.font` and `.foregroundStyle`: a resolved SwiftUI `Font` can't be read
/// back, so a view that styles Markdown passes the AppKit values instead.
struct MarkdownTextStyle {
    var font: NSFont?
    var color: NSColor?
}

extension EnvironmentValues {
    @Entry var markdownTextStyle: MarkdownTextStyle? = nil
}
