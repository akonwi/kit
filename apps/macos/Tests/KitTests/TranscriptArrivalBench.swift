import AppKit
import KitClient
import KitPresentation
import KitTranscript
import SwiftUI
import Testing
@testable import Kit

/// Deterministic arrival workload; no window, daemon, or network. The detached
/// table measures synchronous coordinator work, not display or frame latency.
@MainActor struct TranscriptArrivalBench {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KIT_PERF_ARRIVAL"] == "1"))
    func replay() throws {
        let session = SessionExcerpt(id: "s", title: "Bench", sourceTitle: "", model: "m", thinking: "high",
            workspace: "Bench", date: "", messages: [])
        func event(_ kind: String, sequence: Int, fields: [String: Any] = [:]) throws -> WireSessionEvent {
            var value: [String: Any] = ["kind": kind, "streamId": "stream", "sessionId": "s", "turnId": "t", "sequence": sequence, "messageId": "live"]
            value.merge(fields) { _, new in new }
            return try JSONDecoder().decode(WireSessionEvent.self, from: JSONSerialization.data(withJSONObject: value))
        }
        for fixture in ["short", "long", "mixed"] {
            func reply(_ i: Int) -> String {
                switch fixture {
                case "short": "Reply \(i) with **emphasis**, `code` and <https://example.com>."
                case "long": (0..<10).map { TranscriptScrollBench.reply(i * 100 + $0 * 4) }.joined()
                default: TranscriptScrollBench.reply(i)
                }
            }
            let samples = (0..<25).map { reply(1000 + $0) }
            let latest = samples[0]
            let deltas = try latest.utf8.enumerated().compactMap { index, _ -> WireSessionEvent? in
                guard index.isMultiple(of: 64) else { return nil }
                let value = String(decoding: latest.utf8.dropFirst(index).prefix(64), as: UTF8.self)
                return try event("assistant.text.delta", sequence: 2 + index / 64, fields: ["delta": value, "contentIndex": 0])
            }
            let started = try event("assistant.started", sequence: 1)
            let completed = try event("assistant.completed", sequence: 2 + deltas.count)
            var parsed = 0
            let cache = MarkdownContentCache(links: .kit)
            let cold = samples.map { text in time { parsed += cache.content(for: text).blocks.count } }
            let hot = samples.map { text in time { parsed += cache.content(for: text).blocks.count } }
            #expect(parsed > 0)
            let layout = samples.map { text in
                _ = MarkdownContentCache.kit.content(for: text)
                var height: CGFloat = 0
                let elapsed = time {
                    let host = NSHostingView(rootView: MarkdownView(source: text)
                        .environment(\.mica, MicaTheme(dark: false)).frame(width: 780))
                    height = host.fittingSize.height
                }
                #expect(height > 0)
                return elapsed
            }
            print("ARRIVAL \(fixture) bytes=\(latest.utf8.count) deltas=\(deltas.count) parse-cold=\(median(cold)) cache-hit=\(median(hot)) detached-fit=\(median(layout)) us")
            let rows = (0..<160).map { row in
                TranscriptMessage(id: "row-\(row)", role: row.isMultiple(of: 2) ? "user" : "assistant",
                    text: row.isMultiple(of: 2) ? "Question \(row)" : reply(row), tools: [])
            }
            let recent = Array(rows.suffix(80))
            let presentation = TranscriptPresentationState(), workspace = WorkspaceState(demo: false)
            let theme = MicaTheme(dark: false)
            func input(_ messages: [TranscriptMessage], loading: Bool = false) -> NativeTranscript {
                NativeTranscript(messages: messages, hasHistory: true, historyLoading: loading,
                    historyError: nil, active: true, presentation: presentation, workspace: workspace,
                    resumeRequest: 0, latestOutOfView: .constant(false), loadHistory: {}, theme: theme)
            }
            let before = input(recent), loading = input(recent, loading: true), history = input(rows)
            let expectation = recent.map { "message:" + $0.id }
            var deltaTimes = [Double](), finishTimes = [Double](), noops = [Double](), appends = [Double]()
            var loadings = [Double](), prepends = [Double](), attaches = [Double]()
            let clock = ContinuousClock()
            for i in 0..<26 {
                var projection = try SessionEventProjection(session: session, source: [], activeRunID: "t")
                try projection.apply(started)
                let start = clock.now
                for delta in deltas { try projection.apply(delta) }
                let replay = micros(start.duration(to: clock.now)) / Double(deltas.count)
                #expect(projection.session.messages.isEmpty)
                let finish = clock.now
                try projection.apply(completed)
                let completion = micros(finish.duration(to: clock.now))
                #expect(projection.session.messages.map(\.text) == [latest])

                let next = input(recent + [TranscriptMessage(id: "live", role: "assistant", text: samples[i % samples.count], tools: [])])
                let adapter = NativeTranscriptCoordinator(before)
                let attach = time { adapter.receive(before) }
                let noop = time { adapter.receive(before) }
                let append = time { adapter.receive(next) }
                #expect(adapter.messages.dropFirst().map(\.id) == expectation + ["message:live"])
                adapter.stop()

                let earlier = NativeTranscriptCoordinator(before)
                earlier.receive(before)
                let load = time { earlier.receive(loading) }
                let prepend = time { earlier.receive(history) }
                #expect(earlier.messages.dropFirst().map(\.id) == rows.map { "message:" + $0.id })
                earlier.stop()
                if i > 0 {
                    deltaTimes.append(replay); finishTimes.append(completion); noops.append(noop); appends.append(append)
                    loadings.append(load); prepends.append(prepend); attaches.append(attach)
                }
            }
            print("ARRIVAL \(fixture) delta=\(median(deltaTimes)) completion=\(median(finishTimes)) noop=\(median(noops)) append=\(median(appends)) attach=\(median(attaches)) loading=\(median(loadings)) prepend=\(median(prepends)) us")
        }
    }

    private func time(_ action: () -> Void) -> Double {
        let clock = ContinuousClock(), start = clock.now
        action()
        return micros(start.duration(to: clock.now))
    }
    private func micros(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000_000 + Double(duration.components.attoseconds) / 1e12
    }
    private func median(_ values: [Double]) -> String {
        String(format: "%.2f", values.sorted()[values.count / 2])
    }
}
