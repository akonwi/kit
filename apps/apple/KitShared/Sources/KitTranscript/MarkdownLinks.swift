import Foundation

/// What a Markdown projection links besides web and mail addresses, which
/// it always links. An app supplies its own: Kit links file paths and
/// session mentions (`MarkdownLinks.kit` in KitPresentation).
public struct MarkdownLinks: Sendable {
    /// The link for a code span's text, such as a file path, or nil.
    public var code: @Sendable (String) -> URL?
    /// The link for a Markdown link whose destination isn't an http, https,
    /// or mailto URL, or nil to leave it unlinked.
    public var destination: @Sendable (String) -> URL?
    /// A block's joined inline text with any links the app finds in it.
    public var text: @Sendable (AttributedString) -> AttributedString

    public init(code: @escaping @Sendable (String) -> URL?,
                destination: @escaping @Sendable (String) -> URL?,
                text: @escaping @Sendable (AttributedString) -> AttributedString) {
        self.code = code
        self.destination = destination
        self.text = text
    }

    /// Web and mail addresses only.
    public static let web = MarkdownLinks(code: { _ in nil }, destination: { _ in nil }, text: { $0 })
}
