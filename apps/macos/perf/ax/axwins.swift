import ApplicationServices
let pid = Int32(CommandLine.arguments[1])!
let app = AXUIElementCreateApplication(pid)
var v: CFTypeRef?
let e = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
print("trusted", AXIsProcessTrusted(), "err", e.rawValue, "windows", (v as? [AXUIElement])?.count ?? -1)
for w in (v as? [AXUIElement]) ?? [] { var t: CFTypeRef?; AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t); print("title", t as? String ?? "nil") }
var c: CFTypeRef?; print("children err", AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &c).rawValue, (c as? [AXUIElement])?.count ?? -1)
