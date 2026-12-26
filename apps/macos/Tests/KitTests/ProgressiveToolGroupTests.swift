import AppKit
import KitConversationUI
import KitPresentation
import KitTranscript
import SwiftUI
import Testing
@testable import Kit

@MainActor struct ProgressiveToolGroupTests {
    private func tools(_ count: Int, failed: Set<Int> = [], running: Set<Int> = []) -> [ToolActivity] {
        (0..<count).map {
            ToolActivity(id: "call-\($0)", name: "read", summary: "file\($0).go", output: "contents",
                         failed: failed.contains($0), status: running.contains($0) ? "Running…" : "Completed")
        }
    }

    /// The rendered height of a batch: 4 points above and below, a 24-point
    /// header for a group, and a 28-point row per visible call, 2 points apart.
    private func height(_ tools: [ToolActivity], state: ToolDrawerState, inProgress: Bool = false) async throws -> CGFloat {
        let host = NSHostingView(rootView: ToolActivityView(tools: tools, workspace: WorkspaceState(demo: false),
                                                            state: state, inProgress: inProgress)
            .frame(width: 600).environment(\.mica, MicaTheme(dark: false)))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    @Test func singleCallHasAHeaderOpenWhileLiveAndCollapsedOnceFinished() async throws {
        let state = ToolDrawerState()
        #expect(state.disclosure(count: 1, live: true) == .group(expanded: true))
        #expect(state.disclosure(count: 1, live: false) == .group(expanded: false))
        #expect(try await height(tools(1, running: [0]), state: state, inProgress: true) == 4 + 24 + 2 + 28 + 4)
        #expect(try await height(tools(1), state: state) == 4 + 24 + 4)
        #expect(try await height(tools(1, failed: [0]), state: state) == 4 + 24 + 4)
    }

    @Test func groupsThroughThresholdAreOpenOnlyWhileLive() async throws {
        let state = ToolDrawerState()
        #expect((2...5).map { state.disclosure(count: $0, live: true) } == Array(repeating: .group(expanded: true), count: 4))
        #expect((2...5).map { state.disclosure(count: $0, live: false) } == Array(repeating: .group(expanded: false), count: 4))
        #expect(try await height(tools(5, running: [4]), state: state, inProgress: true) == 4 + 24 + 5 * (2 + 28) + 4)
        #expect(try await height(tools(2), state: state) == 4 + 24 + 4)
    }

    @Test func groupsAboveThresholdAreCollapsed() async throws {
        let state = ToolDrawerState()
        #expect((6...9).map { state.disclosure(count: $0, live: true) } == Array(repeating: .group(expanded: false), count: 4))
        #expect((6...9).map { state.disclosure(count: $0, live: false) } == Array(repeating: .group(expanded: false), count: 4))
        #expect(try await height(tools(6, failed: [0]), state: state) == 4 + 24 + 4)
        #expect(try await height(tools(6, running: [5]), state: state, inProgress: true) == 4 + 24 + 4)
    }

    @Test func explicitChoicesOverrideTheDefaultsForEveryBatch() async throws {
        let state = ToolDrawerState()
        state.expanded = false
        #expect(state.disclosure(count: 3, live: true) == .group(expanded: false))
        #expect(try await height(tools(3, running: [2]), state: state, inProgress: true) == 4 + 24 + 4)
        #expect(state.disclosure(count: 1, live: true) == .group(expanded: false))
        state.expanded = true
        #expect(state.disclosure(count: 9, live: false) == .group(expanded: true))
        #expect(try await height(tools(6), state: state) == 4 + 24 + 6 * (2 + 28) + 4)
        #expect(state.disclosure(count: 1, live: false) == .group(expanded: true))
        #expect(try await height(tools(1), state: state) == 4 + 24 + 2 + 28 + 4)
        state.expanded = nil
        #expect(state.disclosure(count: 6, live: true) == .group(expanded: false))
    }

    @Test func liveBatchGrowsOpenThenCollapsesAboveThresholdAndWhenItFinishes() {
        let state = ToolDrawerState()
        #expect((1...7).map { state.disclosure(count: $0, live: true) }
                == Array(repeating: .group(expanded: true), count: 5) + [.group(expanded: false), .group(expanded: false)])
        #expect(state.disclosure(count: 3, live: false) == .group(expanded: false))
        // Opening a live group before it passes the threshold keeps it open, finished too.
        state.expanded = true
        #expect((5...7).map { state.disclosure(count: $0, live: true) } == Array(repeating: .group(expanded: true), count: 3))
        #expect(state.disclosure(count: 7, live: false) == .group(expanded: true))
    }

    /// The header reads "1 tool call" for a lone call and "N tool calls"
    /// otherwise: its label starts after the 8 pt inset, the 16 pt caret
    /// column and a 10 pt gap, and is as wide as those words.
    @Test(arguments: [(1, "1 tool call"), (3, "3 tool calls")])
    func theHeaderCountsItsCalls(_ count: Int, label: String) async throws {
        let theme = MicaTheme(dark: false)
        let host = NSHostingView(rootView: ToolActivityView(tools: tools(count), workspace: WorkspaceState(demo: false),
                                                            state: ToolDrawerState())
            .frame(width: 600).environment(\.mica, theme).background(theme.surface))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 600, height: 32))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        // The header's middle: 4 pt above it, 12 pt into it.
        try await eventually { TranscriptWidthTests.ink(host, y: 16, background: theme.surface, end: 600) != nil }
        let width = ceil((label as NSString).size(withAttributes: [.font: Typography.shared.font(size: 12, mono: false)]).width)
        let runs = AskRowLayoutTests.runs(host, y: 16, background: theme.surface).filter { $0.lowerBound >= 33 }
        let words = try #require(runs.first.map { $0.lowerBound...(runs.last?.upperBound ?? $0.upperBound) }, "runs \(runs)")
        // Glyphs' side bearings make the ink a little narrower than the words' advance.
        #expect(words.lowerBound >= 34 && words.lowerBound <= 38, "label \(words)")
        #expect(words.upperBound - words.lowerBound <= width && words.upperBound - words.lowerBound >= width - 8,
                "label \(words), \(label) is \(width) wide")
    }

    /// Reasoning before each call folds with its batch. Opened, it returns
    /// muted above the row it led to, in the order the model wrote it, and
    /// the rows keep the text colour: header, reasoning, row, reasoning, row.
    @Test(arguments: [false, true])
    func reasoningFoldsWithItsBatchAndReturnsMutedInOrder(dark: Bool) async throws {
        let theme = MicaTheme(dark: dark)
        let reasoned = [
            ToolActivity(id: "a", name: "read", summary: "a.go", output: "contents", failed: false, status: "Completed",
                         thinking: "The ratio lives in the split tree. Read it first."),
            ToolActivity(id: "b", name: "read", summary: "b.go", output: "contents", failed: false, status: "Completed",
                         thinking: "Then the caller, to see where it is clamped."),
        ]
        let state = ToolDrawerState()
        let host = NSHostingView(rootView: ToolActivityView(tools: reasoned, workspace: WorkspaceState(demo: false), state: state)
            .frame(width: 600).environment(\.mica, theme).foregroundStyle(theme.text).background(theme.surface))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        // Wait for the laid-out height rather than for a fixed time.
        try await eventually { host.layoutSubtreeIfNeeded(); return abs(host.fittingSize.height - (4 + 24 + 4)) < 0.5 }
        // Finished, the batch is its header; the reasoning is folded with the rows.
        #expect(abs(host.fittingSize.height - (4 + 24 + 4)) < 0.5)
        #expect(Self.bands(host, theme: theme).map(\.tone) == [.muted])
        state.expanded = true
        try await eventually { host.layoutSubtreeIfNeeded(); return host.fittingSize.height > 4 + 24 + 2 * (2 + 28) + 4 }
        let bands = Self.bands(host, theme: theme, from: 4 + 24)
        #expect(Self.merged(bands.map(\.tone)) == [.muted, .text, .muted, .text], "bands \(bands)")
        // The reasoning lines up with the rows' titles, 34 points in.
        for band in bands where band.tone == .muted {
            #expect(band.leading >= 34 && band.leading <= 37, "band \(band)")
        }
        state.expanded = false
        try await eventually { host.layoutSubtreeIfNeeded(); return abs(host.fittingSize.height - (4 + 24 + 4)) < 0.5 }
    }

    enum Tone: Equatable { case text, muted }
    struct Band: CustomStringConvertible {
        var top: CGFloat, bottom: CGFloat, leading: CGFloat, tone: Tone
        var description: String { "\(tone) \(top)...\(bottom) from x \(leading)" }
    }

    /// The runs of painted lines from `from` to `to` points down `view`, each toned by its strongest
    /// neutral ink: the text colour's or the muted colour's. Status icons and
    /// chevrons at the edges are left out.
    static func bands(_ view: NSView, theme: MicaTheme, from: CGFloat = 0, to: CGFloat? = nil) -> [Band] {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds),
              let surface = NSColor(theme.surface).usingColorSpace(.sRGB),
              let text = NSColor(theme.text).usingColorSpace(.sRGB),
              let muted = NSColor(theme.muted).usingColorSpace(.sRGB) else { return [] }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        func luminance(_ color: NSColor) -> CGFloat { 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent }
        let background = luminance(surface), textLuminance = luminance(text), mutedLuminance = luminance(muted)
        var bands: [Band] = []
        var current: (top: Int, leading: Int, strongest: CGFloat)?
        for y in Int(from * scale)..<min(bitmap.pixelsHigh, to.map { Int($0 * scale) } ?? .max) {
            var strongest: CGFloat?, leading: Int?
            for x in Int(30 * scale)..<(bitmap.pixelsWide - Int(40 * scale)) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      abs(color.redComponent - color.greenComponent) < 0.03,
                      abs(color.greenComponent - color.blueComponent) < 0.03 else { continue }
                let value = luminance(color)
                guard abs(value - background) > 0.08 else { continue }
                if leading == nil { leading = x }
                if strongest.map({ abs(value - background) > abs($0 - background) }) ?? true { strongest = value }
            }
            if let strongest, let leading {
                if let open = current {
                    current = (open.top, min(open.leading, leading),
                               abs(strongest - background) > abs(open.strongest - background) ? strongest : open.strongest)
                } else {
                    current = (y, leading, strongest)
                }
            } else if let open = current {
                let tone: Tone = abs(open.strongest - textLuminance) < abs(open.strongest - mutedLuminance) ? .text : .muted
                bands.append(Band(top: CGFloat(open.top) / scale, bottom: CGFloat(y) / scale,
                                  leading: CGFloat(open.leading) / scale, tone: tone))
                current = nil
            }
        }
        return bands
    }

    static func merged(_ tones: [Tone]) -> [Tone] {
        tones.reduce(into: []) { result, tone in if result.last != tone { result.append(tone) } }
    }

    @Test func latestGroupStaysLiveBetweenCallsWithoutRevivingPreviousTurn() {
        let tool = ToolActivity(id: "call", name: "read", summary: "file.go", output: "contents", failed: false, status: "Completed")
        let first = TranscriptMessage(id: "first", role: "tools", text: "", tools: [tool])
        let prose = TranscriptMessage(id: "prose", role: "assistant", text: "Next step", tools: [])
        let second = TranscriptMessage(id: "second", role: "tools", text: "", tools: [tool])
        #expect(ToolGroupActivity.liveGroups(in: [first, prose], active: true) == ["first"])
        #expect(ToolGroupActivity.liveGroups(in: [first, prose, second], active: true) == ["second"])
        #expect(ToolGroupActivity.liveGroups(in: [first, prose, second], active: false) == [])
        let user = TranscriptMessage(id: "user", role: "user", text: "Next turn", tools: [])
        #expect(ToolGroupActivity.liveGroups(in: [first, prose, second, user], active: true) == [])
    }
}
