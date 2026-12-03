// scrolldrive <pid> <pt/s> <seconds> [--mode ax|wheel] [--direction down|up] [--x FRAC --y FRAC]
//
// ax (default): scrolls the largest AX scroll area in the app's front window
//   by setting its vertical scroll bar's value at 120 Hz. It needs no pointer
//   or focus, so it never touches the user's input; it exercises the clip
//   view, tiling and row creation, but not the wheel event path.
// wheel: warps the pointer onto the window and posts continuous pixel
//   scroll-wheel CGEvents at the HID tap at 120 Hz (moves the user's pointer).
import AppKit
import ApplicationServices
import Foundation

let args = CommandLine.arguments
guard args.count >= 4, let pid = Int32(args[1]), let speed = Double(args[2]), let seconds = Double(args[3]) else {
    FileHandle.standardError.write("usage: scrolldrive <pid> <pt/s> <seconds> [--mode ax|wheel] [--direction down|up]\n".data(using: .utf8)!)
    exit(2)
}
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let mode = option("--mode") ?? "ax"
// Wheel mode moves the pointer and posts scroll events; never by a typo.
guard mode == "ax" || mode == "wheel" else {
    FileHandle.standardError.write("scrolldrive: --mode must be ax or wheel\n".data(using: .utf8)!)
    exit(2)
}
let down = (option("--direction") ?? "down") == "down"
let xFraction = Double(option("--x") ?? "0.5") ?? 0.5
let yFraction = Double(option("--y") ?? "0.35") ?? 0.35

func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value as? T
}
func size(_ element: AXUIElement) -> CGSize? {
    guard let value: AXValue = attribute(element, kAXSizeAttribute) else { return nil }
    var size = CGSize.zero
    AXValueGetValue(value, .cgSize, &size)
    return size
}
func position(_ element: AXUIElement) -> CGPoint? {
    guard let value: AXValue = attribute(element, kAXPositionAttribute) else { return nil }
    var point = CGPoint.zero
    AXValueGetValue(value, .cgPoint, &point)
    return point
}
func children(_ element: AXUIElement) -> [AXUIElement] { attribute(element, kAXChildrenAttribute) ?? [] }

let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 2)
guard let window: AXUIElement = attribute(app, kAXFocusedWindowAttribute) ?? (attribute(app, kAXWindowsAttribute) as [AXUIElement]?)?.first else {
    FileHandle.standardError.write("scrolldrive: no window (is Accessibility granted?)\n".data(using: .utf8)!)
    exit(1)
}

/// The transcript: the tallest-content scroll area whose document is a table.
func findScrollAreas(_ element: AXUIElement, depth: Int = 0, into found: inout [AXUIElement]) {
    guard depth < 40 else { return }
    if (attribute(element, kAXRoleAttribute) as String?) == kAXScrollAreaRole { found.append(element) }
    for child in children(element) { findScrollAreas(child, depth: depth + 1, into: &found) }
}

let tick = 1.0 / 120
let steps = Int(seconds / tick)
let perStep = speed * tick
let start = Date()

if mode == "ax" {
    var areas: [AXUIElement] = []
    findScrollAreas(window, into: &areas)
    // The transcript: the scroll area holding a table.
    var found: (bar: AXUIElement, table: AXUIElement, viewport: CGFloat)?
    for area in areas {
        guard let bar: AXUIElement = attribute(area, kAXVerticalScrollBarAttribute), let viewport = size(area),
              let table = children(area).first(where: { (attribute($0, kAXRoleAttribute) as String?) == kAXTableRole })
        else { continue }
        if found == nil || viewport.height > found!.viewport { found = (bar, table, viewport.height) }
    }
    guard let (bar, table, viewport) = found else {
        FileHandle.standardError.write("scrolldrive: no transcript table\n".data(using: .utf8)!)
        exit(1)
    }
    /// The table's full height, from its first and last rows' frames.
    func documentHeight() -> CGFloat {
        var count: CFIndex = 0
        AXUIElementGetAttributeValueCount(table, kAXRowsAttribute as CFString, &count)
        guard count > 0 else { return 0 }
        func row(_ index: CFIndex) -> (CGPoint, CGSize)? {
            var values: CFArray?
            AXUIElementCopyAttributeValues(table, kAXRowsAttribute as CFString, index, 1, &values)
            guard let row = (values as? [AXUIElement])?.first, let p = position(row), let s = size(row) else { return nil }
            return (p, s)
        }
        guard let first = row(0), let last = row(count - 1) else { return 0 }
        return last.0.y + last.1.height - first.0.y
    }
    var document = documentHeight()
    for step in 0..<steps {
        // Rows are measured and history pages load as it scrolls; re-read the height 4 times a second.
        if step % 30 == 29 { document = documentHeight() }
        let range = max(1, document - viewport)
        let current = (attribute(bar, kAXValueAttribute) as NSNumber?)?.doubleValue ?? 0
        let next = min(1, max(0, current + (down ? perStep : -perStep) / range))
        AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
        let target = start.addingTimeInterval(Double(step + 1) * tick)
        let wait = target.timeIntervalSinceNow
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }
    print("{\"mode\":\"ax\",\"steps\":\(steps),\"elapsed\":\(Date().timeIntervalSince(start))}")
} else {
    guard let origin = position(window), let frame = size(window) else { exit(1) }
    let point = CGPoint(x: origin.x + frame.width * xFraction, y: origin.y + frame.height * yFraction)
    CGWarpMouseCursorPosition(point)
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.1)
    var remainder = 0.0
    for step in 0..<steps {
        remainder += perStep
        let delta = Int32(remainder.rounded(.down))
        remainder -= Double(delta)
        if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                               wheel1: down ? -delta : delta, wheel2: 0, wheel3: 0) {
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.location = point
            event.post(tap: .cghidEventTap)
        }
        let target = start.addingTimeInterval(Double(step + 1) * tick)
        let wait = target.timeIntervalSinceNow
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }
    print("{\"mode\":\"wheel\",\"steps\":\(steps)}")
}
