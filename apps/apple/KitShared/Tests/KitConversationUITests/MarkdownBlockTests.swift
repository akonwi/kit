import SwiftUI
import Testing
@testable import KitConversationUI

/// Kit/apple/flows/markdown. See the package README for board refs.
@MainActor
struct MarkdownBlockTests {
    private static let callouts: [(kind: MarkdownCalloutKind, title: String, text: String)] = [
        (.note, "", "Each row starts with a new draft."),
        (.tip, "", "Use a delayed response to test the second press."),
        (.important, "", "Keep the draft until the server accepts it."),
        (.warning, "Timeout", "The first request may still arrive."),
        (.caution, "", "Sending again could duplicate the message.")
    ]

    @Test(arguments: [false, true])
    func callouts(dark: Bool) throws {
        let theme = markdownTheme(dark: dark)
        #if os(macOS)
        let width: CGFloat = 556, scale = 2
        #else
        let width: CGFloat = 370, scale = 3
        #endif
        for (kind, title, text) in Self.callouts {
            let body = Text(text).font(.system(size: 16))
                .lineSpacing(24 - 16 * 1.2).padding(.vertical, 2.4).fixedSize(horizontal: false, vertical: true)
            let callout = MarkdownCallout(kind, title: title) { body }.background(theme.surface)
            let image = try render(callout, name: "callout-\(kind.rawValue)",
                                   width: width, theme: theme)
            #expect(image.width == Int(width) * scale)
            // 72.5 points, or a line more for the tip on iPhone.
            let lines = image.width == 1110 && kind == .tip ? 2 : 1
            #expect(abs(Double(image.height) / Double(scale) - (48.5 + 24 * Double(lines))) <= 1.5)
        }
    }

    @Test func calloutsNameTheirKindBeforeTheAuthorsTitle() {
        #expect(MarkdownCalloutKind.allCases.map { $0.heading(title: "") } == ["Note", "Tip", "Important", "Warning", "Caution"])
        #expect(MarkdownCalloutKind.warning.heading(title: "Timeout") == "Warning · Timeout")
    }

    /// A long title wraps and keeps the words, rather than running past the card.
    @Test func aLongCalloutTitleWraps() throws {
        let theme = markdownTheme(dark: false)
        func height(_ title: String) throws -> Int {
            try render(MarkdownCallout(.note, title: title) { EmptyView() }, name: "callout-title-\(title.count)",
                       width: 240, theme: theme).height
        }
        #expect(try height(String(repeating: "Longer title ", count: 8)) > height("Short") * 3 / 2)
    }

    @Test(arguments: [false, true])
    func taskBoxes(dark: Bool) throws {
        let theme = markdownTheme(dark: dark)
        for (state, name) in [(MarkdownCheckbox.State.open, "open"), (.done, "done"), (.current, "current")] {
            let image = try render(MarkdownCheckbox(state).background(theme.surface), name: "task-\(name)", width: nil, theme: theme)
            #if os(macOS)
            #expect(image.width == 32 && image.height == 32)
            #else
            #expect(image.width == 48 && image.height == 48)
            #endif
        }
    }

    private func markdownTheme(dark: Bool) -> ConversationTheme {
        var theme = fixtureTheme(dark: dark)
        func color(_ red: Double, _ green: Double, _ blue: Double) -> Color {
            Color(.sRGB, red: red / 255, green: green / 255, blue: blue / 255)
        }
        theme.success = dark ? color(101, 218, 132) : color(0, 105, 21)
        theme.warning = dark ? color(255, 154, 89) : color(141, 32, 0)
        theme.danger = dark ? color(255, 144, 136) : color(152, 24, 31)
        return theme
    }
}
