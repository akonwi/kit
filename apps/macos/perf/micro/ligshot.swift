import AppKit
import CoreText
for url in try! FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: CommandLine.arguments[1]), includingPropertiesForKeys: nil) where url.pathExtension == "ttf" {
    CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
}
let code = """
func render(_ rows: [Row]) -> Bool {
    guard rows.count >= 2, rows.first != nil else { return false }
    let total = rows.reduce(0) { $0 + $1.height } // sum of heights
    return total <= limit && !rows.isEmpty || x == y ?? z
}
const add = (a, b) => a + b; if (a !== b && c === d) { i++; }
<!-- html --> www ::= /* comment */ |> <=> ... #[attr]
"""
let jb = NSFontManager.shared.font(withFamily: "JetBrains Mono", traits: [], weight: 5, size: 15)!
let off = NSFont(descriptor: jb.fontDescriptor.addingAttributes([.featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kContextualAlternatesType, .selectorIdentifier: kContextualAlternatesOffSelector]]]), size: 15)!
let label = NSFont.systemFont(ofSize: 14, weight: .semibold)
let width = 760.0, block = 190.0
let size = NSSize(width: width, height: block * 2 + 70)
let image = NSImage(size: size)
image.lockFocus()
NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
func draw(_ title: String, _ font: NSFont, top: CGFloat) {
    NSString(string: title).draw(at: NSPoint(x: 16, y: size.height - top - 20), withAttributes: [.font: label, .foregroundColor: NSColor.darkGray])
    NSColor(white: 0.96, alpha: 1).setFill()
    NSRect(x: 12, y: size.height - top - 30 - block + 8, width: width - 24, height: block - 8).fill()
    NSString(string: code).draw(in: NSRect(x: 22, y: size.height - top - 30 - block + 8, width: width - 40, height: block - 18),
                                withAttributes: [.font: font, .foregroundColor: NSColor.black])
}
draw("Now: ligatures on (JetBrains Mono contextual alternates)", jb, top: 6)
draw("Proposed: ligatures off in transcript code blocks", off, top: 6 + block + 30)
image.unlockFocus()
let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
