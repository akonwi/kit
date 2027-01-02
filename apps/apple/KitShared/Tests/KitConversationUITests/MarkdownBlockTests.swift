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

    private static let sends = [["Action", "Requests", "Draft"], ["Send once", "1", "Cleared"],
                                ["Double Return", "1", "Cleared"], ["Timeout", "1", "Kept"]]

    private func table(_ values: [[String]], _ columns: [HorizontalAlignment]) -> some View {
        MarkdownTable(columns: columns, rows: values.count - 1) { row, column in
            Text(values[row.map { $0 + 1 } ?? 0][column])
                .font(.system(size: 15, weight: row == nil ? .semibold : .regular)).lineSpacing(3)
        } scroller: { grid in
            ScrollView(.horizontal) { grid }
        }
    }

    @Test(arguments: [false, true])
    func tables(dark: Bool) throws {
        let theme = markdownTheme(dark: dark)
        #if os(macOS)
        let width: CGFloat = 556, scale = 2
        #else
        let width: CGFloat = 370, scale = 3
        #endif
        let image = try render(table(Self.sends, [.leading, .trailing, .leading]), name: "table", width: width, theme: theme)
        #expect(image.width == Int(width) * scale)
        // Four 41-point rows and the three rules between them. The Mac's
        // system font makes each row a point taller.
        #expect(image.height == (scale == 2 ? 171 : 167) * scale)
    }

    /// Spare room goes to the columns that hold more.
    @Test func columnsFillTheWidthInProportionToWhatTheyHold() {
        #expect(MarkdownTableSizing.widths(ideal: [120, 90, 90], offered: 600) == [240, 180, 180])
        #expect(MarkdownTableSizing.widths(ideal: [100, 100, 100], offered: 400) == [133, 133, 134])
        #expect(MarkdownTableSizing.widths(ideal: [80], offered: 500) == [500])
    }

    /// Prose gives up width before numbers and short labels do.
    @Test func longColumnsWrapAndShortOnesStayWhole() {
        #expect(MarkdownTableSizing.widths(ideal: [60, 440, 240], offered: 400) == [60, 185, 155])
        #expect(MarkdownTableSizing.widths(ideal: [60, 440, 240], offered: 340) == [60, 140, 140])
    }

    /// Past that the table is wider than it's offered, and scrolls.
    @Test func columnsStopNarrowingWhileTheyCanBeRead() {
        #expect(MarkdownTableSizing.widths(ideal: [60, 440, 240], offered: 300) == [60, 140, 140])
        #expect(MarkdownTableSizing.widths(ideal: [60, 440, 240], offered: nil) == [60, 140, 140])
        #expect(MarkdownTableSizing.widths(ideal: [], offered: 300) == [])
    }

    /// The card's 44-point header, its content, and 6 points under it. The
    /// header goes when there's nothing to put in it.
    @Test(arguments: [false, true])
    func fences(dark: Bool) throws {
        let theme = markdownTheme(dark: dark)
        #if os(macOS)
        let width: CGFloat = 556, scale = 2
        #else
        let width: CGFloat = 370, scale = 3
        #endif
        let code = Color.clear.frame(height: 124)
        for (wraps, name) in [(true, "wrapped"), (false, "unwrapped")] {
            let image = try render(MarkdownFence(title: "Swift", copy: {}, wrap: .constant(wraps)) { code }.background(theme.surface),
                                   name: "fence-\(name)", width: width, theme: theme)
            #expect(image.width == Int(width) * scale && image.height == 174 * scale)
        }
        let bare = try render(MarkdownFence(title: "", copy: {}) { code }, name: "fence-bare", width: width, theme: theme)
        #expect(bare.height == 136 * scale)
    }

    /// A diagram's controls are 44-point targets in one order. A card too
    /// narrow for them keeps Open and More.
    @Test(arguments: [false, true])
    func diagramToolbars(dark: Bool) throws {
        let theme = markdownTheme(dark: dark)
        #if os(macOS)
        let widths: [CGFloat] = [556, 240], scale = 2
        #else
        let widths: [CGFloat] = [370, 240], scale = 3
        #endif
        let toolbar = DiagramToolbar(annotating: true, zoomOut: {}, zoomIn: {}, fit: {}, annotate: {}, open: {})
        for width in widths {
            let card = MarkdownFence(title: "Mermaid", copy: {}) { toolbar } content: { Color.clear.frame(height: 60) }
            let image = try render(card.background(theme.surface), name: "diagram-\(Int(width))", width: width, theme: theme)
            #expect(image.width == Int(width) * scale && image.height == 110 * scale)
        }
        #expect(try render(toolbar, name: "toolbar", width: 220, theme: theme).width == 220 * scale)
        #expect(try render(toolbar, name: "toolbar-more", width: 219, theme: theme).width == 88 * scale)
        // Opened alone, a diagram has no Open and always has More.
        let viewer = DiagramToolbar(zoomOut: {}, zoomIn: {}, fit: {}, annotate: {}, open: nil) { Button("Copy Image") {} }
        #expect(try render(viewer, name: "toolbar-viewer", width: 220, theme: theme).width == 220 * scale)
        #expect(try render(viewer, name: "toolbar-viewer-more", width: 219, theme: theme).width == 44 * scale)
    }
}
