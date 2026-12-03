import AppKit
import CoreText
for url in try! FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: CommandLine.arguments[1]), includingPropertiesForKeys: nil) where url.pathExtension == "ttf" {
    CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
}
let code = String(repeating: "    let value12 = compute(\"page\", 304) // measure -> x != y && z >= 0\n", count: 8)
let jb = NSFontManager.shared.font(withFamily: "JetBrains Mono", traits: [], weight: 5, size: 12)!
func with(_ font: NSFont, _ features: [[NSFontDescriptor.FeatureKey: Int]]) -> NSFont {
    NSFont(descriptor: font.fontDescriptor.addingAttributes([.featureSettings: features]), size: font.pointSize)!
}
let caltOff = with(jb, [[.typeIdentifier: kContextualAlternatesType, .selectorIdentifier: kContextualAlternatesOffSelector]])
let allOff = with(jb, [[.typeIdentifier: kContextualAlternatesType, .selectorIdentifier: kContextualAlternatesOffSelector],
                       [.typeIdentifier: kLigaturesType, .selectorIdentifier: kCommonLigaturesOffSelector]])
let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
for (name, attrs) in [("JBM", [NSAttributedString.Key.font: jb] as [NSAttributedString.Key: Any]),
                      ("JBM .ligature=0", [.font: jb, .ligature: 0]),
                      ("JBM calt off", [.font: caltOff]),
                      ("JBM calt+liga off", [.font: allOff]),
                      ("SF Mono", [.font: mono])] {
    let s = NSAttributedString(string: code, attributes: attrs)
    let n = 100
    let t = Date()
    for _ in 0..<n { _ = s.boundingRect(with: NSSize(width: 1e6, height: 1e6), options: [.usesLineFragmentOrigin], context: nil) }
    let ms = Date().timeIntervalSince(t) * 1000 / Double(n)
    print(name, String(format: "%.3f ms per 560-char block", ms))
}
