#if DEBUG || KIT_STREAMING_PLAYGROUND
import AppKit
import Darwin
import QuartzCore
import SwiftUI

@MainActor @Observable final class StreamingMetrics {
    fileprivate private(set) var parses = 0
    fileprivate private(set) var parsePeak = 0.0
    fileprivate private(set) var changes = 0
    private(set) var handoff: CGFloat?
    fileprivate private(set) var frameMean: Double?
    fileprivate private(set) var framePeak = 0.0
    fileprivate private(set) var footprint: Double?
    @ObservationIgnored private var lastHeight: CGFloat?
    @ObservationIgnored private var draftHeight: CGFloat?
    @ObservationIgnored private var previousTick: CFTimeInterval?
    @ObservationIgnored private var intervals = 0
    @ObservationIgnored private var elapsed = 0.0
    @ObservationIgnored private var longest = 0.0

    func reset() {
        parses = 0
        parsePeak = 0
        changes = 0
        handoff = nil
        lastHeight = nil
        draftHeight = nil
        previousTick = nil
        intervals = 0
        elapsed = 0
        longest = 0
        frameMean = nil
        framePeak = 0
        footprint = nil
    }

    func recordParse(_ duration: Duration) {
        let parts = duration.components
        let ms = Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
        parses += 1
        parsePeak = max(parsePeak, ms)
    }

    func recordHeight(_ height: CGFloat, final: Bool) {
        guard height.isFinite, height > 0 else { return }
        if let lastHeight, height != lastHeight { changes += 1 }
        lastHeight = height
        if !final { draftHeight = height }
        // Capture the first swap, not subsequent diagram loads or resizes.
        else if handoff == nil, let draftHeight { handoff = height - draftHeight }
    }

    // Measure callback arrival on the main thread, not the display's nominal refresh rate.
    // Publish in batches so monitoring doesn't invalidate SwiftUI on every frame.
    fileprivate func tick() {
        let now = CACurrentMediaTime()
        defer { previousTick = now }
        guard let previousTick else { return }
        let ms = (now - previousTick) * 1000
        intervals += 1
        elapsed += ms
        longest = max(longest, ms)
    }

    private func sample() {
        if intervals > 0 {
            frameMean = elapsed / Double(intervals)
            framePeak = longest
        }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if result == KERN_SUCCESS { footprint = Double(info.phys_footprint) / 1_048_576 }
    }

    fileprivate func monitor() async {
        guard !Task.isCancelled else { return }
        let target = StreamingFrameTarget(self)
        let link = NSScreen.main?.displayLink(target: target, selector: #selector(StreamingFrameTarget.frame(_:)))
        previousTick = nil
        link?.add(to: .main, forMode: .common)
        defer { link?.invalidate() }
        while !Task.isCancelled {
            sample()
            do { try await Task.sleep(for: .milliseconds(400)) } catch { break }
        }
    }
}

@MainActor private final class StreamingFrameTarget: NSObject {
    let metrics: StreamingMetrics
    init(_ metrics: StreamingMetrics) { self.metrics = metrics }
    @objc func frame(_ link: CADisplayLink) { metrics.tick() }
}

struct StreamingMetricsPanel: View {
    let metrics: StreamingMetrics
    let running: Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.mica) private var theme

    var body: some View {
        let active = running && phase == .active
        VStack(alignment: .leading, spacing: 6) {
            Text("Performance").font(.kit(size: 13, weight: .semibold))
            row("Frame avg / max", metrics.frameMean.map { String(format: "%.1f / %.1f ms", $0, metrics.framePeak) })
                .help("Time between main run loop display callbacks, not GPU render time")
            row("Parses / max", metrics.parses == 0 ? nil : String(format: "%d / %.2f ms", metrics.parses, metrics.parsePeak))
            row("Height changes", String(metrics.changes))
            row("Final height shift", metrics.handoff.map { String(format: "%+.1f pt", Double($0)) })
            row("App memory", metrics.footprint.map { String(format: "%.1f MiB", $0) })
        }
        .font(.kit(size: 12)).foregroundStyle(theme.text)
        .task(id: active) { if active { await metrics.monitor() } }
    }

    private func row(_ title: String, _ value: String?) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(theme.muted)
            Spacer(minLength: 0)
            Text(value ?? "—").monospacedDigit()
        }
        .lineLimit(1).minimumScaleFactor(0.85)
        .accessibilityElement(children: .combine)
    }
}
#endif
