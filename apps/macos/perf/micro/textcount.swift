import AppKit
import SwiftUI
import ObjectiveC

var measures = 0, draws = 0
extension NSAttributedString {
    @objc func counted_boundingRect(with size: NSSize, options: NSString.DrawingOptions, context: NSStringDrawingContext?) -> NSRect {
        measures += 1
        return counted_boundingRect(with: size, options: options, context: context)
    }
    @objc func counted_draw(with rect: NSRect, options: NSString.DrawingOptions, context: NSStringDrawingContext?) {
        draws += 1
        counted_draw(with: rect, options: options, context: context)
    }
}
func swizzle(_ a: Selector, _ b: Selector) {
    method_exchangeImplementations(class_getInstanceMethod(NSAttributedString.self, a)!, class_getInstanceMethod(NSAttributedString.self, b)!)
}
swizzle(#selector(NSAttributedString.boundingRect(with:options:context:)), #selector(NSAttributedString.counted_boundingRect(with:options:context:)))
swizzle(#selector(NSAttributedString.draw(with:options:context:)), #selector(NSAttributedString.counted_draw(with:options:context:)))

let para = String(repeating: "Selection content strong image result column reuse viewport text. ", count: 8)
_ = NSApplication.shared
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled], backing: .buffered, defer: false)

func run<V: View>(_ name: String, _ view: V, selectable: Bool = false) {
    measures = 0; draws = 0
    let host = NSHostingView(rootView: view)
    host.sizingOptions = [.intrinsicContentSize]
    host.translatesAutoresizingMaskIntoConstraints = false
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 900))
    window.contentView = container
    container.addSubview(host)
    NSLayoutConstraint.activate([host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                                 host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                                 host.topAnchor.constraint(equalTo: container.topAnchor)])
    container.layoutSubtreeIfNeeded()
    let m1 = measures
    container.display()
    CATransaction.flush()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    print(String(format: "%-46@ measures %2d (layout %2d)  draws %2d  height %.0f", name as NSString, measures, m1, draws, host.frame.height))
}
let width: CGFloat = 760
run("Text", Text(para).frame(width: width, alignment: .leading))
run("Text fixedSize", Text(para).frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true))
run("VStack{Text} fixedSize", VStack(alignment: .leading, spacing: 10) { Text(para) }.frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true))
run("VStack{Text,Text} fixedSize", VStack(alignment: .leading, spacing: 10) { Text(para); Text(para) }.frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true))
run("row chain", VStack(alignment: .leading, spacing: 10) { Text(para) }
    .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .center).padding(.horizontal, 24).padding(.vertical, 12))
run("row chain + lineSpacing", VStack(alignment: .leading, spacing: 10) { Text(para).lineSpacing(5) }
    .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .center).padding(.horizontal, 24).padding(.vertical, 12))
run("row chain + textSelection", VStack(alignment: .leading, spacing: 10) { Text(para).lineSpacing(5) }.textSelection(.enabled)
    .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .center).padding(.horizontal, 24).padding(.vertical, 12))
run("row chain + frame(maxWidth) inner", VStack(alignment: .leading, spacing: 10) { Text(para) }.frame(maxWidth: .infinity, alignment: .leading)
    .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .center).padding(.horizontal, 24).padding(.vertical, 12))
run("HStack firstTextBaseline list item", VStack(alignment: .leading) { HStack(alignment: .firstTextBaseline, spacing: 10) { Text("•").frame(minWidth: 18, alignment: .trailing); VStack(alignment: .leading) { Text(para) } } }
    .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true))
run("code: H ScrollView{Text}", VStack(alignment: .leading) { ScrollView(.horizontal) { Text(para).padding(14).frame(maxWidth: .infinity, alignment: .leading) } }
    .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true))
run("row chain + onGeometryChange", VStack(alignment: .leading, spacing: 10) { Text(para) }
    .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .center).padding(.horizontal, 24).padding(.vertical, 12)
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in })
run("+ GeometryReader background", VStack(alignment: .leading, spacing: 10) { Text(para).background { GeometryReader { g in Color.clear.preference(key: K.self, value: g.frame(in: .global).minY) } } }
    .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true))
struct K: PreferenceKey { static var defaultValue: CGFloat = 0; static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() } }
