import AppKit
import SwiftUI
import Testing
@testable import Kit

/// Headless scroll benchmark; runs only with KIT_PERF_BENCH set. See apps/macos/perf/README.md.
@MainActor struct TranscriptScrollBench {
    static func reply(_ n: Int) -> String {
        var s = "## Overview \(n)\n\nThis reply explains the change in some detail, with `inline code`, **strong** text and a [link](https://example.com).\n\n"
        for section in 0..<(n % 4 == 0 ? 3 : 1) {
            s += "### Part \(section)\n\n"
            s += String(repeating: "A paragraph of prose that wraps across several lines in the reading column, describing what changed and why it matters. ", count: 3) + "\n\n"
            s += "- First point about the design\n- Second point with `code`\n- Third point that is a little longer and wraps onto a second line in the column\n\n"
            s += "```swift\n" + String(repeating: "    let value\(section) = compute(\"page\", 304) // measure -> x != y && z >= 0\n", count: 8) + "```\n\n"
        }
        return s
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KIT_PERF_BENCH"] != nil))
    func scrollThroughLongTranscript() async throws {
        var rows: [TranscriptMessage] = []
        for i in 0..<40 {
            rows.append(TranscriptMessage(id: "q\(i)", role: "user", text: "Question \(i): how does the layout work?", tools: []))
            rows.append(TranscriptMessage(id: "a\(i)", role: "assistant", text: Self.reply(i), tools: []))
        }
        let input = NativeTranscript(messages: rows, hasHistory: false, historyLoading: false,
            historyError: nil, active: false, presentation: TranscriptPresentationState(),
            workspace: WorkspaceState(demo: false), resumeRequest: 0, latestOutOfView: .constant(false),
            loadHistory: {}, theme: MicaTheme(dark: false), reading: TranscriptReadingState())
        let adapter = NativeTranscriptCoordinator(input)
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 1200, height: 900))
        // As in the app's SwiftUI window; otherwise the table stitches each
        // new row into the key view loop itself, which the app never does.
        window.autorecalculatesKeyViewLoop = ProcessInfo.processInfo.environment["KIT_PERF_BENCH_MANUAL_KEYLOOP"] == nil
        window.contentView = adapter.scroll
        defer { adapter.stop(); window.close() }
        adapter.receive(input)
        func pump() async throws {
            for _ in 0..<3 {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        try await pump()
        // A profiler attaches to this process by the pid it writes here.
        if let file = ProcessInfo.processInfo.environment["KIT_PERF_BENCH_PIDFILE"] {
            try "\(getpid())".write(toFile: file, atomically: true, encoding: .utf8)
            try await Task.sleep(for: .seconds(3))
        }
        let clip = adapter.scroll.contentView
        var total: Duration = .zero
        for pass in 0..<5 {
            // Up from the bottom, then down from the top, in 300 pt steps.
            for direction in [-1.0, 1.0] {
                let clock = ContinuousClock()
                let wallStart = Date().timeIntervalSince1970
                let start = clock.now
                var steps = 0
                while true {
                    let maxY = max(0, adapter.table.frame.height - clip.bounds.height)
                    var y = clip.bounds.origin.y + 300 * direction
                    y = min(max(0, y), maxY)
                    if y == clip.bounds.origin.y || steps > 2000 { break }
                    clip.scroll(to: NSPoint(x: 0, y: y))
                    adapter.scroll.reflectScrolledClipView(clip)
                    try await pump()
                    steps += 1
                }
                let elapsed = clock.now - start
                if pass >= 2 { total += elapsed }
                print("BENCH pass \(pass) dir \(direction) steps \(steps) \(elapsed)")
                print("BENCHT {\"name\": \"p\(pass)\(direction < 0 ? "up" : "down")\", \"start\": \(wallStart), \"end\": \(Date().timeIntervalSince1970)}")
            }
        }
        print("BENCH total(passes 2-4) \(total)")
    }
}
