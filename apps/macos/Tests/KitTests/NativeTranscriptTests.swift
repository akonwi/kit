import KitPresentation
import AppKit
import KitConversationUI
import SwiftUI
import Testing
@testable import Kit

@MainActor struct NativeTranscriptTests {
    private final class FlippedDocument: NSView {
        override var isFlipped: Bool { true }
    }

    @Test func duplicateRowsKeepLatestContentAndStablePositionsAcrossUpdates() {
        let first = TranscriptMessage(id: "a", role: "assistant", text: "First", tools: [])
        let latest = TranscriptMessage(id: "a", role: "assistant", text: "Latest", tools: [])
        let other = TranscriptMessage(id: "b", role: "user", text: "Next question", tools: [])
        let input = NativeTranscript(messages: [first, other, latest],
            hasHistory: true, historyLoading: false, historyError: nil, active: false,
            presentation: TranscriptPresentationState(), workspace: WorkspaceState(demo: false),
            resumeRequest: 0, latestOutOfView: .constant(false), loadHistory: {}, theme: MicaTheme(dark: false))
        let adapter = NativeTranscriptCoordinator(input)
        defer { adapter.stop() }
        for _ in 0..<2 {
            adapter.receive(input)
            #expect(adapter.messages.map(\.id) == ["native-transcript-header", "message:a", "message:b"])
            #expect(Array(adapter.messages.dropFirst()).map(\.text) == ["Latest", "Next question"])
            #expect(adapter.table.numberOfRows == 3)
            #expect(adapter.indices == ["native-transcript-header": 0, "message:a": 1, "message:b": 2])
        }
        let next = NativeTranscript(messages: [other, latest, latest],
            hasHistory: false, historyLoading: false, historyError: nil, active: false,
            presentation: input.presentation, workspace: input.workspace,
            resumeRequest: 0, latestOutOfView: .constant(false), loadHistory: {}, theme: input.theme)
        adapter.receive(next)
        #expect(adapter.messages.map(\.id) == ["message:b", "message:a"])
        #expect(adapter.messages.map(\.text) == ["Next question", "Latest"])
        #expect(adapter.table.numberOfRows == 2)
        #expect(adapter.indices == ["message:b": 0, "message:a": 1])
    }

    @Test func incrementalUpdatesMatchAFreshTranscript() {
        func message(_ id: String, _ text: String, role: String = "assistant") -> TranscriptMessage {
            TranscriptMessage(id: id, role: role, text: text, tools: [])
        }
        let presentation = TranscriptPresentationState(), workspace = WorkspaceState(demo: false)
        let theme = MicaTheme(dark: false)
        func input(_ messages: [TranscriptMessage], hasHistory: Bool = true) -> NativeTranscript {
            NativeTranscript(messages: messages, hasHistory: hasHistory, historyLoading: false, historyError: nil,
                active: true, presentation: presentation, workspace: workspace, resumeRequest: 0,
                latestOutOfView: .constant(false), loadHistory: {}, theme: theme)
        }
        let a = message("a", "First", role: "user"), b = message("b", "Partial"), c = message("c", "Third")
        let steps: [(String, NativeTranscript)] = [
            ("initial", input([a, b])),
            ("append", input([a, b, c])),
            ("tail edit", input([a, b, message("c", "Third, revised")])),
            ("middle edit", input([a, message("b", "Complete"), message("c", "Third, revised")])),
            ("prepend history", input([message("z", "Older", role: "user"), a, message("b", "Complete"), message("c", "Third, revised")])),
            ("remove", input([message("z", "Older", role: "user"), a, message("c", "Third, revised")])),
            ("duplicate of retained row", input([message("z", "Older", role: "user"), a, message("c", "Third, revised"), message("a", "Replayed")])),
            ("after duplicate", input([message("z", "Older", role: "user"), a, message("c", "Third, revised"), message("d", "Fourth")])),
            ("history exhausted", input([message("z", "Older", role: "user"), a, message("c", "Third, revised"), message("d", "Fourth")], hasHistory: false)),
            ("cleared", input([], hasHistory: false))
        ]
        let adapter = NativeTranscriptCoordinator(steps[0].1)
        defer { adapter.stop() }
        for (name, step) in steps {
            adapter.receive(step)
            let fresh = NativeTranscriptCoordinator(step)
            fresh.receive(step)
            defer { fresh.stop() }
            #expect(adapter.messages == fresh.messages, "\(name)")
            #expect(adapter.indices == fresh.indices, "\(name)")
            #expect(adapter.table.numberOfRows == fresh.messages.count, "\(name)")
        }
        // The duplicate step keeps the first position with the latest value.
        let replayed = steps[6].1
        adapter.receive(replayed)
        #expect(adapter.messages.map(\.id) == ["native-transcript-header", "message:z", "message:a", "message:c"])
        #expect(adapter.messages.map(\.text).dropFirst() == ["Older", "Replayed", "Third, revised"])
    }

    @Test func finishingATurnAtTheLatestMessagesReleasesHistoryWithoutWaiting() async throws {
        final class Releases { var count = 0 }
        let releases = Releases()
        func input(active: Bool) -> NativeTranscript {
            NativeTranscript(messages: [TranscriptMessage(id: "a", role: "assistant", text: "Answer", tools: [])],
                hasHistory: true, historyLoading: false, historyError: nil, active: active,
                presentation: TranscriptPresentationState(), workspace: WorkspaceState(demo: false),
                resumeRequest: 0, latestOutOfView: .constant(false), loadHistory: {}, theme: MicaTheme(dark: false),
                hasLoadedHistory: true, releaseHistory: { releases.count += 1 }, historyReleaseDelay: .seconds(60))
        }
        let adapter = NativeTranscriptCoordinator(input(active: true))
        defer { adapter.stop() }
        adapter.receive(input(active: true))
        try await Task.sleep(for: .milliseconds(50))
        #expect(releases.count == 0)
        adapter.receive(input(active: false))
        try await Task.sleep(for: .milliseconds(50))
        #expect(releases.count == 1)
    }

    @Test func transcriptColumnRemainsCenteredAcrossResizes() async throws {
        let input = NativeTranscript(messages: [
            TranscriptMessage(id: "message", role: "user", text: "Identical transcript content", tools: [])
        ], hasHistory: false, historyLoading: false, historyError: nil, active: false,
           presentation: TranscriptPresentationState(), workspace: WorkspaceState(demo: false),
           resumeRequest: 0, latestOutOfView: .constant(false), loadHistory: {}, theme: MicaTheme(dark: false))
        let adapter = NativeTranscriptCoordinator(input)
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 700))
        window.contentView = adapter.scroll
        window.orderFront(nil)
        defer { adapter.stop(); window.close() }
        adapter.receive(input)
        for width: CGFloat in [900, 1700, 600, 1700] {
            window.setContentSize(NSSize(width: width, height: 700))
            try await Task.sleep(for: .milliseconds(200))
            adapter.scroll.layoutSubtreeIfNeeded()
            adapter.table.layoutSubtreeIfNeeded()
            let cell = try #require(adapter.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NativeTranscriptCell)
            let frame = cell.convert(cell.bounds, to: adapter.scroll.contentView)
            #expect(abs(frame.midX - adapter.scroll.contentView.bounds.midX) < 1,
                    "Cell \(frame), viewport \(adapter.scroll.contentView.bounds), table \(adapter.table.frame)")
        }
    }

    @Test func progressiveGroupsResizeNativeRowsAndRespectManualExpansion() async throws {
        let presentation = TranscriptPresentationState()
        let workspace = WorkspaceState(demo: false)
        var count = 1
        var active = true
        func input() -> NativeTranscript {
            let tools = (0..<count).map {
                ToolActivity(id: "call-\($0)", name: "read", summary: "file\($0).go", output: "contents", failed: $0 == 0, status: "Completed")
            }
            return NativeTranscript(messages: [TranscriptMessage(id: "group", role: "tools", text: "", tools: tools)],
                hasHistory: false, historyLoading: false, historyError: nil, active: active,
                presentation: presentation, workspace: workspace, resumeRequest: 0,
                latestOutOfView: .constant(false), loadHistory: {}, theme: MicaTheme(dark: false))
        }
        let adapter = NativeTranscriptCoordinator(input())
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 700))
        window.contentView = adapter.scroll
        window.orderFront(nil)
        defer { adapter.stop(); window.close() }
        func height(matching predicate: (CGFloat) -> Bool) async throws -> CGFloat {
            let deadline = ContinuousClock.now.advanced(by: eventuallyLimit)
            while ContinuousClock.now < deadline {
                let value = adapter.table.rect(ofRow: 0).height
                if predicate(value) { return value }
                try await Task.sleep(for: .milliseconds(20))
            }
            let value = adapter.table.rect(ofRow: 0).height
            #expect(predicate(value), "Unexpected tool group height: \(value)")
            return value
        }
        // Rows are 28 points and the group header 24, two points apart.
        let row: CGFloat = 28, header: CGFloat = 24, gap: CGFloat = 2
        func equals(_ expected: CGFloat) -> (CGFloat) -> Bool { { abs($0 - expected) < 0.5 } }
        adapter.receive(input())
        // A live lone call is its header and its row; the batch's chrome is the rest.
        let single = try await height(matching: equals(86))
        let chrome = single - header - gap - row
        // A second call joins it, still open.
        count = 2
        adapter.receive(input())
        _ = try await height(matching: equals(chrome + header + 2 * (gap + row)))
        #expect(adapter.distanceFromBottom < 1)
        count = 5
        adapter.receive(input())
        let open = try await height(matching: equals(chrome + header + 5 * (gap + row)))
        // Above the threshold a live group collapses to its header.
        count = 6
        adapter.receive(input())
        _ = try await height(matching: equals(chrome + header))
        #expect(adapter.distanceFromBottom < 1)
        presentation.drawer(for: "group").expanded = true
        _ = try await height { $0 > open }
        count = 7
        adapter.receive(input())
        _ = try await height { $0 > open }
        active = false
        adapter.receive(input())
        #expect(presentation.drawer(for: "group").disclosure(count: count, live: false) == .group(expanded: true))
        presentation.drawer(for: "group").expanded = nil
        _ = try await height(matching: equals(chrome + header))
        // Finishing the turn folds a group through the threshold, and a lone call, to its header.
        count = 3; active = true
        adapter.receive(input())
        _ = try await height(matching: equals(chrome + header + 3 * (gap + row)))
        active = false
        adapter.receive(input())
        _ = try await height(matching: equals(chrome + header))
        count = 1
        adapter.receive(input())
        _ = try await height(matching: equals(chrome + header))
        active = true
        adapter.receive(input())
        _ = try await height(matching: equals(single))
    }

    /// A turn as loaded and as it runs: the reasoning before each call is
    /// muted inside its batch, folded with it once the turn is over and back
    /// in order when opened, while the reply stays in the text colour.
    @Test(arguments: [false, true])
    func reasoningFoldsIntoToolGroupsWhileTheReplyStays(live: Bool) async throws {
        let theme = MicaTheme(dark: false)
        let presentation = TranscriptPresentationState()
        let tools = [
            ToolActivity(id: "a", name: "read", summary: "a.go", output: "contents", failed: false, status: "Completed",
                         thinking: "The ratio lives in the split tree. Read it first."),
            ToolActivity(id: "b", name: "read", summary: "b.go", output: "contents", failed: false,
                         status: live ? "Running…" : "Completed", thinking: "Then the caller, to see where it is clamped."),
        ]
        var active = live
        var messages = [TranscriptMessage(id: "group", role: "tools", text: "", tools: tools)]
        if !live { messages.append(TranscriptMessage(id: "reply", role: "assistant", text: "Clamped before the resize.", tools: [])) }
        func input() -> NativeTranscript {
            NativeTranscript(messages: messages, hasHistory: false, historyLoading: false, historyError: nil, active: active,
                presentation: presentation, workspace: WorkspaceState(demo: false), resumeRequest: 0,
                latestOutOfView: .constant(false), loadHistory: {}, theme: theme)
        }
        let adapter = NativeTranscriptCoordinator(input())
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 700))
        window.contentView = adapter.scroll
        window.orderFront(nil)
        defer { adapter.stop(); window.close() }
        adapter.receive(input())
        // Cell padding, then the batch's 4 pt inset and its 24 pt header.
        let below: CGFloat = 12 + 4 + 24
        let header: CGFloat = 12 + 4 + 24 + 4 + 12
        func groupHeight() -> CGFloat { adapter.table.rect(ofRow: 0).height }
        /// The tones of a row's lines, below `skip` points of it, as the transcript paints them.
        func tones(row: Int, skip: CGFloat = 0) -> [ProgressiveToolGroupTests.Tone] {
            adapter.table.layoutSubtreeIfNeeded()
            let frame = adapter.scroll.convert(adapter.table.rect(ofRow: row), from: adapter.table)
            let top = adapter.scroll.isFlipped ? frame.minY : adapter.scroll.bounds.height - frame.maxY
            let bands = ProgressiveToolGroupTests.bands(adapter.scroll, theme: theme, from: top + skip, to: top + frame.height)
            return ProgressiveToolGroupTests.merged(bands.map(\.tone))
        }
        func tones() -> [ProgressiveToolGroupTests.Tone] { tones(row: 0, skip: below) }
        if live {
            // Running, the batch is open: reasoning, row, reasoning, row.
            try await eventually { groupHeight() > header + 2 * (2 + 28) }
            try await eventually { tones() == [.muted, .text, .muted, .text] }
            // The turn ends with its reply: the batch folds to its header.
            active = false
            messages[0].tools[1] = ToolActivity(id: "b", name: "read", summary: "b.go", output: "contents", failed: false,
                status: "Completed", thinking: "Then the caller, to see where it is clamped.")
            messages.append(TranscriptMessage(id: "reply", role: "assistant", text: "Clamped before the resize.", tools: []))
            adapter.receive(input())
        }
        try await eventually { abs(groupHeight() - header) < 0.5 }
        #expect(adapter.messages.map(\.id) == ["message:group", "message:reply"])
        // The reply reads in the text colour.
        try await eventually { tones(row: 1) == [.text] }
        // Opened, the reasoning returns muted, in order.
        presentation.drawer(for: "group").expanded = true
        try await eventually { groupHeight() > header + 2 * (2 + 28) }
        try await eventually { tones() == [.muted, .text, .muted, .text] }
        presentation.drawer(for: "group").expanded = false
        try await eventually { abs(groupHeight() - header) < 0.5 }
    }

    @Test func pluginMessageRowExpandsByTurnAcrossLiveAndPersistedRows() async throws {
        let presentation = TranscriptPresentationState()
        let workspace = WorkspaceState(demo: false)
        let text = (1...12).map { "Line \($0) of the autoresearch instructions." }.joined(separator: "\n\n")
        let origin = PluginMessageOrigin(pluginID: "autoresearch", turnID: "turn_plugin")
        func input(_ id: String) -> NativeTranscript {
            NativeTranscript(messages: [TranscriptMessage(id: id, role: "plugin", text: text, tools: [], plugin: origin)],
                hasHistory: false, historyLoading: false, historyError: nil, active: false,
                presentation: presentation, workspace: workspace, resumeRequest: 0,
                latestOutOfView: .constant(false), loadHistory: {}, theme: MicaTheme(dark: false))
        }
        let adapter = NativeTranscriptCoordinator(input("live-plugin-turn_plugin"))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 700))
        window.contentView = adapter.scroll
        window.orderFront(nil)
        defer { adapter.stop(); window.close() }
        func height(matching predicate: (CGFloat) -> Bool) async throws -> CGFloat {
            let deadline = ContinuousClock.now.advanced(by: eventuallyLimit)
            while ContinuousClock.now < deadline {
                let value = adapter.table.rect(ofRow: 0).height
                if predicate(value) { return value }
                try await Task.sleep(for: .milliseconds(20))
            }
            let value = adapter.table.rect(ofRow: 0).height
            #expect(predicate(value), "Unexpected plugin message height: \(value)")
            return value
        }
        adapter.receive(input("live-plugin-turn_plugin"))
        #expect(adapter.messages.map(\.plugin) == [origin])
        let collapsed = try await height { $0 > 0 && $0 < 70 }
        presentation.drawer(for: "plugin:turn_plugin").expanded = true
        let expanded = try await height { $0 > collapsed + 200 }
        // The persisted row replaces the live one and keeps the turn's choice.
        adapter.receive(input("pluginmsg_a"))
        #expect(adapter.messages.map(\.id) == ["message:pluginmsg_a"])
        _ = try await height { abs($0 - expanded) < 1 }
        presentation.drawer(for: "plugin:turn_plugin").expanded = false
        _ = try await height { abs($0 - collapsed) < 1 }
    }

    @Test func longResponseStartsAtBeginningAndNavigatesRenderedHeadings() async throws {
        let reading = TranscriptReadingState()
        let presentation = TranscriptPresentationState()
        let workspace = WorkspaceState(demo: false)
        var rows = [TranscriptMessage(id: "question", role: "user", text: "Explain the design", tools: [])]
        var active = true
        func input(resume: Int = 0) -> NativeTranscript {
            NativeTranscript(messages: rows, hasHistory: false, historyLoading: false,
                historyError: nil, active: active, presentation: presentation, workspace: workspace,
                resumeRequest: resume, latestOutOfView: .constant(false), loadHistory: {},
                theme: MicaTheme(dark: false), reading: reading)
        }
        let adapter = NativeTranscriptCoordinator(input())
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 400))
        window.contentView = adapter.scroll
        window.orderFront(nil)
        defer { adapter.stop(); window.close() }
        func settle(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: eventuallyLimit)
            while !predicate(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(predicate())
        }
        adapter.receive(input())
        try await settle { adapter.table.rect(ofRow: 0).height != 90 }
        rows.append(TranscriptMessage(id: "answer", role: "assistant", text:
            "## Overview\n\n" + String(repeating: "A paragraph explaining the design.\n\n", count: 15)
            + "## Details\n\n" + String(repeating: "Implementation detail.\n\n", count: 15), tools: []))
        active = false
        adapter.receive(input())
        try await settle { reading.location?.sections.count == 2 && adapter.anchor()?.id == "message:answer" }
        #expect(abs(adapter.anchor()?.inset ?? -100) < 1)
        #expect(reading.location?.sections.map(\.title) == ["Overview", "Details"])
        let details = try #require(reading.location?.sections.last)
        reading.navigate?(details.id)
        try await settle { reading.location?.selected == 1 }
        #expect(abs((adapter.anchor()?.inset ?? 0) - details.offset - 12) < 1)
        adapter.receive(input(resume: 1))
        try await settle { adapter.distanceFromBottom < 1 }

        // A response arriving while the reader is above the bottom leaves the
        // same message and intra-message position visible.
        reading.navigate?(try #require(reading.location?.sections.first?.id))
        let before = try #require(adapter.anchor())
        active = true
        adapter.receive(input(resume: 1))
        rows.append(TranscriptMessage(id: "second", role: "assistant", text: rows[1].text, tools: []))
        active = false
        adapter.receive(input(resume: 1))
        try await Task.sleep(for: .milliseconds(200))
        #expect(adapter.anchor()?.id == before.id)
        #expect(abs((adapter.anchor()?.inset ?? 0) - before.inset) < 1)

        // Opening a snapshot containing the same long answer starts at Latest.
        let restored = NativeTranscriptCoordinator(input())
        defer { restored.stop() }
        window.contentView = restored.scroll
        restored.receive(input())
        try await settle { restored.table.rect(ofRow: rows.count - 1).height > 400 }
        #expect(restored.distanceFromBottom < 1)
        active = true
        restored.receive(input())
        rows.append(TranscriptMessage(id: "short", role: "assistant", text: "Done.", tools: []))
        active = false
        restored.receive(input())
        try await settle { restored.table.rect(ofRow: rows.count - 1).height < 90 }
        #expect(restored.distanceFromBottom < 1)
    }

    @Test func fadingDraftGrowsThroughIntermediateHeights() async throws {
        let draft = PacedAssistantDraft()
        let text = "# The art of making software feel fast\n\n" + String(repeating:
            "There's an interesting distinction between software that **is fast** and software that **feels fast**. They are surprisingly different engineering problems.\n\n", count: 12)
        draft.receive(AssistantDraft(id: "long", text: text), generation: "live")
        let presentation = TranscriptPresentationState(), workspace = WorkspaceState(demo: false)
        func input(_ messages: [TranscriptMessage] = [], resume: Int = 0) -> NativeTranscript {
            NativeTranscript(messages: messages, hasHistory: false, historyLoading: false, historyError: nil,
                active: messages.isEmpty, presentation: presentation, workspace: workspace,
                resumeRequest: resume, latestOutOfView: .constant(false), loadHistory: {}, theme: MicaTheme(dark: false),
                draft: draft, draftID: draft.id)
        }
        let adapter = NativeTranscriptCoordinator(input())
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 540, height: 340))
        window.contentView = adapter.scroll
        window.orderFront(nil)
        defer { draft.reset(); adapter.stop(); window.close() }
        adapter.receive(input())
        let final = TranscriptMessage(id: "long", role: "assistant", text: text, tools: [])
        draft.complete(final, generation: "live")
        adapter.receive(input([final]))
        #expect(adapter.messages.last?.role == "assistant-draft")
        var heights: [CGFloat] = []
        for _ in 0..<160 {
            try await Task.sleep(for: .milliseconds(50))
            let height = adapter.table.rect(ofRow: 0).height
            if heights.last != height { heights.append(height) }
            if height > 340 { break }
        }
        #expect(heights.filter { $0 > 60 && $0 < 340 }.count >= 5)
        #expect((heights.last ?? 0) > 340)
        draft.skipCompletion()
        adapter.receive(input([final], resume: 1))
        #expect(adapter.messages.last?.text == text)
        try await eventually { adapter.distanceFromBottom < 1 }
    }

    enum LatestRequest: CaseIterable { case none, beforeOverflow, afterOverflow }

    @Test(arguments: LatestRequest.allCases)
    func streamingOverflowHoldsTheStartUnlessLatestIsRequested(latest: LatestRequest) async throws {
        let draft = PacedAssistantDraft()
        let presentation = TranscriptPresentationState()
        let workspace = WorkspaceState(demo: false)
        var rows = [TranscriptMessage(id: "question", role: "user", text: "Tell me more.", tools: [])]
        var request = 0
        var active = true
        func input() -> NativeTranscript {
            NativeTranscript(messages: rows, hasHistory: false, historyLoading: false, historyError: nil,
                active: active, presentation: presentation, workspace: workspace, resumeRequest: request,
                latestOutOfView: .constant(false), loadHistory: {}, theme: MicaTheme(dark: false),
                draft: draft, draftID: draft.id)
        }
        let adapter = NativeTranscriptCoordinator(input())
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 340))
        window.contentView = adapter.scroll
        window.orderFront(nil)
        defer { adapter.stop(); window.close() }
        func publish(_ text: String) {
            draft.receive(AssistantDraft(id: "answer", text: text), generation: "live")
            draft.stream.flush()
            adapter.receive(input())
        }
        func replyHeight() -> CGFloat {
            guard let row = adapter.indices["message:answer"] else { return 0 }
            return adapter.table.rect(ofRow: row).height
        }
        func atStart() -> Bool {
            adapter.anchor()?.id == "message:answer" && abs(adapter.anchor()?.inset ?? -100) < 1
        }
        adapter.receive(input())
        let opening = "An opening sentence."
        publish(opening)
        try await eventually { replyHeight() > 0 && replyHeight() < 89 && adapter.distanceFromBottom < 1 }

        if latest == .beforeOverflow {
            request += 1
            adapter.receive(input())
        }
        let tall = opening + String(repeating: "\n\nA full paragraph of streamed text.", count: 32)
        publish(tall)
        try await eventually {
            replyHeight() > adapter.scroll.contentSize.height + 20
                && (latest == .beforeOverflow ? adapter.distanceFromBottom < 1 : atStart())
        }
        if latest == .afterOverflow {
            request += 1
            adapter.receive(input())
            try await eventually { adapter.distanceFromBottom < 1 }
        }

        let previousHeight = replyHeight()
        let longer = tall + String(repeating: "\n\nAnother paragraph.", count: 6)
        publish(longer)
        try await eventually {
            replyHeight() > previousHeight + 20 && (latest == .none ? atStart() : adapter.distanceFromBottom < 1)
        }

        let markdown = "## An opening sentence\n\n" + longer + "\n\n```swift\nlet done = true\n```"
        draft.receive(nil, generation: "live")
        rows.append(TranscriptMessage(id: "answer", role: "assistant", text: markdown, tools: []))
        active = false
        adapter.receive(input())
        try await eventually {
            replyHeight() > adapter.scroll.contentSize.height + 20 && adapter.arrival == nil
                && (latest == .none ? atStart() : adapter.distanceFromBottom < 1)
        }
        #expect(adapter.messages.last?.text == markdown)
    }

    @Test func nestedWheelScrollingChainsAtBoundaries() {
        let outer = NativeTranscriptScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        let body = FlippedDocument(frame: NSRect(x: 0, y: 0, width: 500, height: 1200))
        outer.documentView = body
        let inner = NSScrollView(frame: NSRect(x: 30, y: 30, width: 350, height: 180))
        body.addSubview(inner)
        let output = FlippedDocument(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        inner.documentView = output
        inner.layoutSubtreeIfNeeded()
        #expect(outer.verticalRecipient(from: output, delta: 10) === outer)
        #expect(outer.verticalRecipient(from: output, delta: -10) === inner)
        inner.contentView.scroll(to: NSPoint(x: 0, y: 100))
        #expect(outer.verticalRecipient(from: output, delta: 10) === inner)
        #expect(outer.verticalRecipient(from: output, delta: -10) === inner)
        inner.contentView.scroll(to: NSPoint(x: 0, y: output.bounds.height - inner.contentSize.height))
        #expect(outer.verticalRecipient(from: output, delta: -10) === outer)
        output.frame.size.height = inner.contentSize.height
        inner.contentView.scroll(to: .zero)
        #expect(outer.verticalRecipient(from: output, delta: 10) === outer)
        #expect(outer.verticalRecipient(from: output, delta: -10) === outer)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KIT_NATIVE_TRANSCRIPT_TEST"] == "1"))
    func productionAdapterPreservesReadingAndFollowsGrowth() async throws {
        let presentation = TranscriptPresentationState()
        let workspace = WorkspaceState(demo: false)
        var outOfView = false
        var historyRequests = 0
        func messages(_ range: Range<Int>) -> [TranscriptMessage] {
            range.map { TranscriptMessage(id: "m\($0)", role: "assistant",
                text: "### Message \($0)\n\n" + String(repeating: "Wrapping **markdown** prose for the transcript.\n\n", count: $0 % 4 + 1), tools: []) }
        }
        var rows = messages(20..<1020)
        func input(resume: Int = 0) -> NativeTranscript {
            NativeTranscript(messages: rows, hasHistory: true, historyLoading: false,
                historyError: nil, active: true, presentation: presentation, workspace: workspace,
                resumeRequest: resume, latestOutOfView: Binding(get: { outOfView }, set: { outOfView = $0 }),
                loadHistory: { historyRequests += 1 }, theme: MicaTheme(dark: false))
        }
        let adapter = NativeTranscriptCoordinator(input())
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 700))
        window.contentView = adapter.scroll
        window.orderFront(nil)
        defer { adapter.stop(); window.close() }
        func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }
        adapter.receive(input())
        try await settle()
        #expect(adapter.distanceFromBottom < 1)
        #expect(outOfView == false)
        for _ in 0..<3 {
            rows[rows.count - 1].text += "\n\nNew streamed paragraph."
            adapter.receive(input())
            try await settle()
            #expect(adapter.distanceFromBottom < 1)
        }
        // Repeated wheel input must continue moving while row measurements and
        // otherwise unchanged SwiftUI updates arrive between events.
        var progress = 0
        let upward = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
            wheelCount: 1, wheel1: 40, wheel2: 0, wheel3: 0))
        for _ in 0..<30 {
            let beforeWheel = try #require(adapter.anchor())
            adapter.scroll.scrollWheel(with: try #require(NSEvent(cgEvent: upward)))
            adapter.receive(input())
            try await Task.sleep(for: .milliseconds(35))
            let afterWheel = try #require(adapter.anchor())
            if afterWheel.id != beforeWheel.id || afterWheel.inset < beforeWheel.inset - 0.5 { progress += 1 }
        }
        #expect(progress >= 25)
        #expect(adapter.distanceFromBottom > 8)

        adapter.scroll.contentView.scroll(to: NSPoint(x: 0, y: 150))
        adapter.scroll.reflectScrolledClipView(adapter.scroll.contentView)
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
            wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        adapter.scroll.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        try await settle()
        #expect(historyRequests > 0)
        #expect(outOfView)
        let before = try #require(adapter.anchor())
        rows.insert(contentsOf: messages(0..<20), at: 0)
        adapter.receive(input())
        try await settle()
        let after = try #require(adapter.anchor())
        #expect(after.id == before.id)
        #expect(abs(after.inset - before.inset) < 1)
        // At the absolute top, the loading header must not become the anchor.
        adapter.scroll.contentView.scroll(to: .zero)
        adapter.scroll.reflectScrolledClipView(adapter.scroll.contentView)
        adapter.scroll.scrollWheel(with: try #require(NSEvent(cgEvent: upward)))
        try await settle()
        let atTop = try #require(adapter.anchor())
        #expect(atTop.id == "message:m0")
        let older = (1...20).reversed().map {
            TranscriptMessage(id: "older-\($0)", role: "assistant", text: "Earlier message \($0)", tools: [])
        }
        rows.insert(contentsOf: older, at: 0)
        adapter.receive(input())
        try await settle()
        let afterTopPage = try #require(adapter.anchor())
        let oldFirstRow = 21
        let oldFirstInset = adapter.scroll.contentView.bounds.minY - adapter.table.rect(ofRow: oldFirstRow).minY
        #expect(abs(oldFirstInset - atTop.inset) < 1)
        #expect(adapter.scroll.contentView.bounds.minY > 240)
        let reading = afterTopPage
        rows[rows.count - 1].text += "\n\nOffscreen update."
        adapter.receive(input())
        try await settle()
        #expect(adapter.anchor()?.id == reading.id)
        #expect(abs((adapter.anchor()?.inset ?? 0) - reading.inset) < 1)
        window.setContentSize(NSSize(width: 450, height: 700))
        try await settle()
        #expect(adapter.anchor()?.id == reading.id)
        adapter.receive(input(resume: 1))
        try await settle()
        #expect(adapter.distanceFromBottom < 1)
        #expect(outOfView == false)
        func cells(_ view: NSView) -> Int {
            (view is NativeTranscriptCell ? 1 : 0) + view.subviews.reduce(0) { $0 + cells($1) }
        }
        #expect(cells(adapter.table) < 40)
        let tools = (0..<40).map {
            ToolActivity(id: "tool-\($0)", name: "bash", summary: "go test ./...",
                output: String(repeating: "ok package tests passed\n", count: 30), failed: false)
        }
        rows.append(TranscriptMessage(id: "drawer", role: "tools", text: "", tools: tools))
        adapter.receive(input(resume: 1))
        try await settle()
        let drawerRow = rows.count
        let collapsedHeight = adapter.table.rect(ofRow: drawerRow).height
        let drawer = presentation.drawer(for: "drawer")
        drawer.expanded = true
        var previousHeight = collapsedHeight
        for _ in 0..<15 {
            try await Task.sleep(for: .milliseconds(16))
            let height = adapter.table.rect(ofRow: drawerRow).height
            #expect(height >= previousHeight)
            previousHeight = height
        }
        #expect(previousHeight > collapsedHeight)
        #expect(adapter.distanceFromBottom < 1)
        drawer.selectedTool = tools.last?.id
        try await settle()
        #expect(adapter.table.rect(ofRow: drawerRow).height > previousHeight)
        #expect(adapter.distanceFromBottom < 1)
        let cell = try #require(adapter.table.view(atColumn: 0, row: drawerRow, makeIfNecessary: false) as? NativeTranscriptCell)
        #expect(cell.layer?.masksToBounds == true)
        drawer.expanded = false
        try await settle()
        #expect(adapter.table.rect(ofRow: drawerRow).height == collapsedHeight)
        #expect(adapter.distanceFromBottom < 1)
        drawer.expanded = true
        try await settle()
        #expect(adapter.distanceFromBottom < 1)
        let bitmap = try #require(adapter.scroll.bitmapImageRepForCachingDisplay(in: adapter.scroll.bounds))
        adapter.scroll.cacheDisplay(in: adapter.scroll.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: "/tmp/kit-native-transcript.png"))
    }
}

#if DEBUG || KIT_STREAMING_PLAYGROUND
extension NativeTranscriptTests {
    @Test func playgroundConversationHandsOffToMeasuredFinalRow() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let player = StreamingPlayer(file: file)
        player.transcript = true
        player.togglePause()
        for _ in 0..<4 { player.step() }
        #expect(PlaygroundConversation.history(phase: player.phase).map(\.role) ==
                ["user", "assistant", "user", "assistant", "tools", "assistant"])
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 660, height: 450))
        window.contentView = NSHostingView(rootView: PlaygroundTranscript(player: player))
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(450))
        player.skip()
        try await eventually { player.metrics.handoff != nil }
        #expect(player.status == "Complete")
        #expect(player.reference == StreamingExample.prose.source)
    }
}

extension NativeTranscriptTests {
    @Test(arguments: [StreamingPlayer.ImageMode.loaded, .delayed, .failed])
    func imageSurvivesCompletion(mode: StreamingPlayer.ImageMode) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let player = StreamingPlayer(file: file)
        player.example = .imagesHTML
        player.imageMode = mode
        player.transcript = true
        player.togglePause()
        for _ in 0..<6 { player.step() }
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 660, height: 600))
        window.contentView = NSHostingView(rootView: PlaygroundTranscript(player: player))
        window.orderFront(nil)
        defer { window.close() }
        let images = player.images
        try await eventually { images.phases.count == 1 }
        let key = try #require(images.phases.keys.first)
        var loaded: Date?
        if mode == .loaded {
            try await eventually { if case .loaded = images.phases[key] { return true }; return false }
            if case .loaded(_, let date) = images.phases[key] { loaded = date }
        } else if mode == .failed {
            try await eventually { if case .failed = images.phases[key] { return true }; return false }
        } else {
            guard case .loading = images.phases[key] else { Issue.record("Expected pending image"); return }
        }
        try await Task.sleep(for: .milliseconds(350))
        player.interrupt()
        try await eventually { player.metrics.handoff != nil }
        if mode == .delayed {
            try await eventually { if case .loaded = images.phases[key] { return true }; return false }
        }
        #expect(player.images === images)
        #expect(player.metrics.handoff == 0)
        if mode == .failed {
            guard case .failed = images.phases[key] else { Issue.record("Expected alt text fallback"); return }
            return
        }
        guard case .loaded(let icon, let date) = images.phases[key] else { Issue.record("Expected loaded image"); return }
        #expect(icon.width == 256)
        #expect(icon.height == 256)
        if let loaded { #expect(date == loaded) }
    }
}
#endif
