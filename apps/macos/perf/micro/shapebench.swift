import AppKit
import CoreText
for url in try! FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: CommandLine.arguments[1]), includingPropertiesForKeys: nil) where url.pathExtension == "ttf" {
    CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
}
let prose = String(repeating: "Selection content strong image result() column reuse viewport text. Tool inline link render() page emphasis selection accessibility. ", count: 4)
let code = String(repeating: "    let value12 = compute(\"page\", 304) // measure -> x != y && z >= 0\n", count: 8)
let sf = NSFont.systemFont(ofSize: 14)
let jb = NSFontManager.shared.font(withFamily: "JetBrains Mono", traits: [], weight: 5, size: 12)!
for (name, font, text) in [("SF prose", sf, prose), ("JBM prose", jb, prose), ("SF code", sf, code), ("JBM code", jb, code)] {
    let s = NSAttributedString(string: text, attributes: [.font: font])
    let n = 200
    let t = Date()
    for _ in 0..<n { _ = s.boundingRect(with: NSSize(width: 700, height: 1e6), options: [.usesLineFragmentOrigin], context: nil) }
    let ms = Date().timeIntervalSince(t) * 1000 / Double(n)
    print(name, text.count, "chars", String(format: "%.3f ms/measure, %.2f µs/char", ms, ms * 1000 / Double(text.count)))
}
