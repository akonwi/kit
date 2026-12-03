import ApplicationServices
import AppKit
let pid = Int32(CommandLine.arguments[1])!
func attr(_ e: AXUIElement, _ n: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func names(_ e: AXUIElement) -> [String] { var v: CFArray?; AXUIElementCopyAttributeNames(e, &v); return (v as? [String]) ?? [] }
func params(_ e: AXUIElement) -> [String] { var v: CFArray?; AXUIElementCopyParameterizedAttributeNames(e, &v); return (v as? [String]) ?? [] }
func actions(_ e: AXUIElement) -> [String] { var v: CFArray?; AXUIElementCopyActionNames(e, &v); return (v as? [String]) ?? [] }
func short(_ v: CFTypeRef?) -> String {
    guard let v else { return "nil" }
    if let s = v as? String { return "\"" + s.prefix(70) + (s.count > 70 ? "…" : "") + "\"" }
    if CFGetTypeID(v) == AXUIElementGetTypeID() { return "<element \((attr(v as! AXUIElement, kAXRoleAttribute) as? String) ?? "?")>" }
    if CFGetTypeID(v) == AXValueGetTypeID() {
        let ax = v as! AXValue
        if AXValueGetType(ax) == .cfRange { var r = CFRange(); AXValueGetValue(ax, .cfRange, &r); return "{\(r.location),\(r.length)}" }
        return "<AXValue \(AXValueGetType(ax).rawValue)>"
    }
    if let a = v as? [Any] { return "[\(a.count)]" }
    return String(describing: v).prefix(60).description
}
func attributed(_ e: AXUIElement) -> [String] {
    guard let n = attr(e, kAXNumberOfCharactersAttribute) as? Int, n > 0 else { return [] }
    var range = CFRange(location: 0, length: n)
    let r = AXValueCreate(.cfRange, &range)!
    var v: CFTypeRef?
    guard AXUIElementCopyParameterizedAttributeValue(e, kAXAttributedStringForRangeParameterizedAttribute as CFString, r, &v) == .success,
          let s = v as? NSAttributedString else { return ["  attributed: unavailable"] }
    var out: [String] = []
    s.enumerateAttributes(in: NSRange(location: 0, length: s.length)) { attrs, range, _ in
        let text = (s.string as NSString).substring(with: range).replacingOccurrences(of: "\n", with: "⏎")
        let desc = attrs.keys.map(\.rawValue).sorted().map { key -> String in
            let value = attrs[NSAttributedString.Key(key)]!
            switch key {
            case "AXFont": return "AXFont=" + ((value as? [String: Any]).map { d in "\(d["AXFontName"] ?? "?") \(d["AXFontSize"] ?? "?") family=\(d["AXFontFamily"] ?? "-") visible=\(d["AXVisibleName"] ?? "-")" } ?? "?")
            case "AXLink": return "AXLink=" + short(value as CFTypeRef)
            case "AXForegroundColor", "AXBackgroundColor":
                let c = value as! CGColor
                return key + "=" + (NSColor(cgColor: c)?.usingColorSpace(.sRGB).map { String(format: "%.2f,%.2f,%.2f,%.2f", $0.redComponent, $0.greenComponent, $0.blueComponent, $0.alphaComponent) } ?? "?")
            default: return key + "=" + short(value as CFTypeRef)
            }
        }
        out.append("  run \"\(text.prefix(40))\": " + desc.joined(separator: " "))
    }
    return out
}
func walk(_ e: AXUIElement, _ d: Int) {
    let pad = String(repeating: "  ", count: d)
    let role = (attr(e, kAXRoleAttribute) as? String) ?? "?"
    var line = pad + role
    for k in [kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXURLAttribute, kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute, kAXFocusedAttribute, kAXEnabledAttribute] {
        if let v = attr(e, k) { line += " \(k.replacingOccurrences(of: "AX", with: ""))=\(short(v))" }
    }
    print(line)
    for k in ["AXDescription", "AXIdentifier", "AXEnabled", "AXPlaceholderValue"] where names(e).contains(k) {
        print(pad + "  value \(k)=" + short(attr(e, k)))
    }
    if let rotors = attr(e, "AXCustomRotors") as? [AnyObject] {
        for r in rotors {
            let el = r as! AXUIElement
            print(pad + "  rotor names=" + names(el).sorted().joined(separator: ",") + " label=" + short(attr(el, "AXCustomRotorLabel")) + " type=" + short(attr(el, "AXCustomRotorType")) + " desc=" + short(attr(el, "AXDescription")) + " title=" + short(attr(el, "AXTitle")))
        }
    }
    if role != "AXWindow" && role != "AXApplication" {
        print(pad + "  attrs: " + names(e).sorted().joined(separator: ","))
        print(pad + "  params: " + params(e).sorted().joined(separator: ","))
        print(pad + "  actions: " + actions(e).sorted().joined(separator: ","))
        for l in attributed(e) { print(pad + l) }
    }
    for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, d + 1) }
}
let app = AXUIElementCreateApplication(pid)
for w in (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] where (attr(w, kAXTitleAttribute) as? String) == "ProseAXProbe" { walk(w, 0) }
