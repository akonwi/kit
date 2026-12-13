import Foundation
import KitClient
import KitTranscript

extension MarkdownLinks {
    /// Kit's links: a code span that is exactly a file path opens it
    /// (ADR 0050), a file:// link stays one so a client on the file's
    /// machine may show it in a browser tab while others open the path, a
    /// link to a file and its lines opens them, and `#[session:<id>]`
    /// mentions link the session.
    public static let kit = MarkdownLinks(
        code: { code in FilePaths.codePath(code).flatMap { FilePaths.link($0) } },
        destination: { destination in
            if let url = URL(string: destination), BrowserAddress.isLocalFile(url) { return url }
            guard let file = FilePaths.linkedLocation(destination: destination) else { return nil }
            return FilePaths.link(file.path, lines: file.lines)
        },
        text: { SessionMentions.linked($0) })
}

extension MarkdownContentCache {
    /// Kit's transcripts and files, read with Kit's links.
    @MainActor public static let kit = MarkdownContentCache(links: .kit)
}
