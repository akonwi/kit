// framewatch <pid> <seconds> [--start-file PATH]
// Streams one window of <pid> with ScreenCaptureKit at up to 240 Hz and
// counts frames whose status is .complete (the window presented new
// content). Prints JSON: frames, fps, and the gaps between new frames.
import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

final class Watcher: NSObject, SCStreamOutput, @unchecked Sendable {
    var times: [Double] = []
    let lock = NSLock()
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw),
              status == .complete else { return }
        let t = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6
        lock.lock(); times.append(t); lock.unlock()
    }
}

let args = CommandLine.arguments
guard args.count >= 3, let pid = Int32(args[1]), let seconds = Double(args[2]) else {
    FileHandle.standardError.write("usage: framewatch <pid> <seconds>\n".data(using: .utf8)!)
    exit(2)
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
}

_ = NSApplication.shared
let watcher = Watcher()
Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
        guard let window = windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
            FileHandle.standardError.write("no window for pid \(pid)\n".data(using: .utf8)!)
            exit(1)
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width) / 4
        config.height = Int(window.frame.height) / 4
        config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        config.queueDepth = 8
        config.showsCursor = false
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(watcher, type: .screen, sampleHandlerQueue: DispatchQueue(label: "frames"))
        try await stream.startCapture()
        print("FRAMEWATCH_STARTED"); fflush(stdout)
        try await Task.sleep(for: .seconds(seconds))
        try await stream.stopCapture()
        watcher.lock.lock()
        let times = watcher.times
        watcher.lock.unlock()
        var gaps: [Double] = []
        for i in 1..<max(1, times.count) { gaps.append(times[i] - times[i - 1]) }
        let span = (times.last ?? 0) - (times.first ?? 0)
        let result: [String: Any] = [
            "frames": times.count,
            "fps": span > 0 ? Double(times.count - 1) / (span / 1000) : 0,
            "gap_p50_ms": percentile(gaps, 0.5), "gap_p95_ms": percentile(gaps, 0.95),
            "gap_p99_ms": percentile(gaps, 0.99), "gap_max_ms": gaps.max() ?? 0,
            "gaps_over_17ms": gaps.filter { $0 > 17 }.count,
            "gaps_over_25ms": gaps.filter { $0 > 25 }.count,
            "gaps_over_50ms": gaps.filter { $0 > 50 }.count,
            "gaps_over_100ms": gaps.filter { $0 > 100 }.count,
            "time_in_gaps_over_17ms": gaps.filter { $0 > 17 }.reduce(0, +),
        ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(data: data, encoding: .utf8)!)
        exit(0)
    } catch {
        FileHandle.standardError.write("framewatch: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
}
RunLoop.main.run()
