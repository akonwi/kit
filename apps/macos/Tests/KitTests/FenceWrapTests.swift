import AppKit
import KitConversationUI
import KitPresentation
import SwiftUI
import Testing
@testable import Kit

/// A fenced card's Wrap choice: code and diff fences start wrapped, a fence
/// drawn with box-drawing characters starts unwrapped, and the reader's
/// choice, kept by the transcript or preview showing the card, decides
/// whether it wraps or scrolls sideways.
@MainActor struct FenceWrapTests {
    static let width: CGFloat = 400
    static let code = "func fetch(_ url: URL) async throws -> Data {\n"
        + "    let (data, response) = try await session.data(from: url, delegate: metrics, retries: 3)\n"
        + "    return data\n}\n"
    static let tree = "apps/macos\n├── CodeTextView.swift\n└── NativeTranscript.swift   the reused rows of the transcript and their measured heights\n"
    static let diff = "@@ -1,2 +1,2 @@\n context\n"
        + "-        let sessions = try await client.sessions(matching: snapshot.query, limit: 50)\n"
        + "+        let sessions = try await client.sessions(matching: snapshot.query, limit: snapshot.pageSize, includeArchived: true)\n"

    /// A card laid out 400 points wide, at its own height, with no window,
    /// keeping its choice in `scope` when given one.
    @MainActor struct Shown {
        let host: NSView

        init(_ view: some View, scope: FenceWrapScope? = nil) {
            let theme = MicaTheme(dark: false)
            let host = NSHostingView(rootView: view.frame(width: FenceWrapTests.width)
                .environment(\.mica, theme).environment(\.fenceWrap, scope).background(theme.surface))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            self.host = host
        }

        func find<View: NSView>(_ type: View.Type, in view: NSView? = nil) -> [View] {
            let view = view ?? host
            return ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { find(type, in: $0) }
        }

        /// The code views, top to bottom.
        var codesTopDown: [CodeNSTextView] {
            func top(_ view: NSView) -> CGFloat {
                let rect = view.convert(view.bounds, to: host)
                return host.isFlipped ? rect.minY : host.bounds.height - rect.maxY
            }
            return find(CodeNSTextView.self).sorted { top($0) < top($1) }
        }

        /// How many lines the code lays out: one per source line unwrapped.
        func fragments(_ code: CodeNSTextView) throws -> Int {
            let manager = try #require(code.layoutManager)
            let container = try #require(code.textContainer)
            manager.ensureLayout(for: container)
            var count = 0
            manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { _, _, _, _, _ in
                count += 1
            }
            return count
        }
    }

    /// A scope holding one choice for `card`.
    func scope(_ wraps: Bool, for card: FenceWrapCard) -> FenceWrapScope {
        let state = FenceWrapState()
        state.set(wraps, for: card, in: "message:1")
        return FenceWrapScope(state: state, id: "message:1")
    }

    /// A card follows its default until the reader chooses; a choice holds
    /// only in its scope, and leaving a scope forgets its choices.
    @Test func choicesHoldInTheirScopeUntilItGoes() {
        let state = FenceWrapState()
        let card = FenceWrapCard(position: "", language: "swift", source: Self.code)
        #expect(state.wraps(card, in: "message:1", default: true))
        #expect(!state.wraps(card, in: "message:1", default: false))
        state.set(false, for: card, in: "message:1")
        #expect(!state.wraps(card, in: "message:1", default: true))
        #expect(state.wraps(card, in: "message:2", default: true))
        #expect(state.wraps(FenceWrapCard(position: "", language: "", source: Self.code), in: "message:1", default: true))
        #expect(state.wraps(FenceWrapCard(position: "/1", language: "swift", source: Self.code), in: "message:1", default: true))
        state.retain(scopes: ["message:2"])
        #expect(state.wraps(card, in: "message:1", default: true))
    }

    /// Turned off, code keeps its lines whole in a scroll view as wide as
    /// its longest line: four source lines, four laid out.
    @Test func codeTurnedOffScrollsSideways() throws {
        let card = FenceWrapCard(position: "", language: "swift", source: Self.code)
        let shown = Shown(CodeBlock(language: "swift", source: Self.code), scope: scope(false, for: card))
        let code = try #require(shown.find(CodeNSTextView.self).first)
        #expect(shown.find(NSScrollView.self).count == 1)
        #expect(code.frame.width > Self.width)
        #expect(try shown.fragments(code) == 4)
    }

    /// Without a choice, the same code wraps inside the card.
    @Test func codeStartsWrapped() throws {
        let shown = Shown(CodeBlock(language: "swift", source: Self.code), scope: FenceWrapScope(state: FenceWrapState(), id: "message:1"))
        let code = try #require(shown.find(CodeNSTextView.self).first)
        #expect(shown.find(NSScrollView.self).isEmpty)
        #expect(try shown.fragments(code) > 4)
    }

    /// A tree starts unwrapped; turned on, it wraps inside the card.
    @Test func boxDrawingTurnedOnWraps() throws {
        let card = FenceWrapCard(position: "", language: "", source: Self.tree)
        let unchosen = Shown(CodeBlock(language: "", source: Self.tree), scope: FenceWrapScope(state: FenceWrapState(), id: "message:1"))
        #expect(unchosen.find(NSScrollView.self).count == 1)
        let shown = Shown(CodeBlock(language: "", source: Self.tree), scope: scope(true, for: card))
        let code = try #require(shown.find(CodeNSTextView.self).first)
        #expect(shown.find(NSScrollView.self).isEmpty)
        #expect(code.frame.width < Self.width)
        #expect(try shown.fragments(code) > 3)
    }

    /// Turned off, a diff fence draws each line as one row in a scroll view
    /// instead of wrapping its rows; without a choice, its rows wrap.
    @Test func aDiffFenceTurnedOffScrollsSideways() throws {
        let card = FenceWrapCard(position: "", language: "diff", source: Self.diff)
        let off = Shown(DiffFence(language: "diff", source: Self.diff), scope: scope(false, for: card))
        #expect(off.find(NSScrollView.self).count == 1)
        #expect(off.find(CodeNSTextView.self).isEmpty)
        let on = Shown(DiffFence(language: "diff", source: Self.diff), scope: FenceWrapScope(state: FenceWrapState(), id: "message:1"))
        #expect(on.find(NSScrollView.self).isEmpty)
        #expect(on.find(CodeNSTextView.self).count == 4)
        // Each line is one 20-point row unwrapped, so the card is shorter.
        #expect(off.host.fittingSize.height < on.host.fittingSize.height)
    }

    /// Two identical fences in one message keep their own choices: turning
    /// the first off leaves the second wrapped.
    @Test func identicalFencesKeepTheirOwnChoices() throws {
        let fence = "```swift\n" + Self.code + "```\n"
        let state = FenceWrapState()
        state.set(false, for: FenceWrapCard(position: "/0", language: "swift", source: Self.code), in: "message:1")
        let shown = Shown(MarkdownView(source: fence + "\n" + fence), scope: FenceWrapScope(state: state, id: "message:1"))
        let codes = shown.codesTopDown
        try #require(codes.count == 2)
        #expect(shown.find(NSScrollView.self).count == 1)
        #expect(codes[0].frame.width > Self.width)
        #expect(try shown.fragments(codes[0]) == 4)
        #expect(codes[1].frame.width < Self.width)
        #expect(try shown.fragments(codes[1]) > 4)
    }

    /// The same fence in two items of one list keeps its own choice in each:
    /// the first item's, the second block of item 0 of block 0, turned off,
    /// leaves the second item's wrapped.
    @Test func fencesInListItemsKeepTheirOwnChoices() throws {
        let indented = Self.code.split(separator: "\n").map { "  " + $0 }.joined(separator: "\n")
        let item = "- item\n\n  ```swift\n" + indented + "\n  ```\n"
        let state = FenceWrapState()
        state.set(false, for: FenceWrapCard(position: "/0.0/1", language: "swift", source: Self.code), in: "message:1")
        let shown = Shown(MarkdownView(source: item + "\n" + item), scope: FenceWrapScope(state: state, id: "message:1"))
        let codes = shown.codesTopDown
        try #require(codes.count == 2)
        #expect(codes.map(\.string) == [Self.code, Self.code])
        #expect(shown.find(NSScrollView.self).count == 1)
        #expect(try shown.fragments(codes[0]) == 4)
        #expect(try shown.fragments(codes[1]) > 4)
    }

    /// A diagram's or figure's source shown because it couldn't be drawn
    /// keeps its own wrapping: a tree scrolls even where a choice to wrap
    /// its card is kept, and code wraps.
    @Test func undrawnSourceKeepsItsWrapping() throws {
        let card = FenceWrapCard(position: "", language: "mermaid", source: Self.tree)
        let tree = Shown(CodeBlock(language: "mermaid", source: Self.tree, offersWrap: false), scope: scope(true, for: card))
        #expect(tree.find(NSScrollView.self).count == 1)
        let code = Shown(CodeBlock(language: "mermaid", source: Self.code, offersWrap: false))
        #expect(code.find(NSScrollView.self).isEmpty)
    }

    /// A transcript forgets a message's choices once the message is gone.
    @Test func theTranscriptForgetsChoicesForMessagesItNoLongerHolds() {
        let presentation = TranscriptPresentationState()
        let card = FenceWrapCard(position: "", language: "swift", source: Self.code)
        presentation.fenceWraps.set(false, for: card, in: "message:1")
        presentation.fenceWraps.set(false, for: card, in: "message:2")
        presentation.retainDrawers(for: [TranscriptMessage(id: "message:2", role: "assistant", text: "```swift\n" + Self.code + "```", tools: [])])
        #expect(presentation.fenceWraps.wraps(card, in: "message:1", default: true))
        #expect(!presentation.fenceWraps.wraps(card, in: "message:2", default: true))
    }
}
