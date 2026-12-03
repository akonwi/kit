// winshot <pid> <out.png>: captures the app's largest window with ScreenCaptureKit.
import AppKit
import ScreenCaptureKit
let a = CommandLine.arguments
_ = NSApplication.shared
let pid = Int32(a[1])!
Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let w = content.windows.filter({ $0.owningApplication?.processID == pid && $0.windowLayer == 0 })
            .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else { print("no window"); exit(1) }
        let config = SCStreamConfiguration()
        config.width = Int(w.frame.width) * 2; config.height = Int(w.frame.height) * 2
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: config)
        let rep = NSBitmapImageRep(cgImage: image)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2]))
        print("ok"); exit(0)
    } catch { print(error); exit(1) }
}
RunLoop.main.run()
