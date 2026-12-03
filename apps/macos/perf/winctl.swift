// winctl <pid> [x y w h]: prints (and optionally sets) the app's first window frame via AX.
import ApplicationServices
import Foundation
let a = CommandLine.arguments
let pid = Int32(a[1])!
print("trusted:", AXIsProcessTrusted())
let app = AXUIElementCreateApplication(pid)
var windows: CFTypeRef?
let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
guard err == .success, let list = windows as? [AXUIElement], let w = list.first else { print("no window", err.rawValue); exit(1) }
if a.count >= 6 {
    var p = CGPoint(x: Double(a[2])!, y: Double(a[3])!), s = CGSize(width: Double(a[4])!, height: Double(a[5])!)
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!)
}
var pos: CFTypeRef?, size: CFTypeRef?
AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pos)
AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &size)
print(pos!, size!)
