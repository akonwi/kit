import AppKit
import SwiftUI

/// Own native editing commands in the dock’s AppKit field editor.
struct InteractionTextInput: NSViewRepresentable {
    @Environment(\.mica) private var theme
    @Binding var text: String
    let prompt: String
    let submit: () -> Void
    let previous: () -> Void
    let cancel: () -> Void
    /// Whether the field takes focus when it appears.
    var autofocus = true
    /// Whether focusing puts the caret after the text instead of selecting it,
    /// as after dictating into the field.
    var caretAtEnd = false
    var focusRequest: UUID?
    var returnFocus: (() -> Void)?

    func makeNSView(context: Context) -> InteractionInputBox {
        let box = InteractionInputBox()
        box.field.delegate = context.coordinator
        if autofocus { requestFocus(box) }
        return box
    }

    private func requestFocus(_ box: InteractionInputBox, enteringFromComposer: Bool = false) {
        let caretAtEnd = caretAtEnd
        DispatchQueue.main.async { [weak box] in
            guard let box, box.window != nil, box.field.isEnabled else { return }
            if enteringFromComposer {
                box.field.selectText(nil)
            } else {
                box.window?.makeFirstResponder(box.field)
            }
            if caretAtEnd, let editor = box.field.currentEditor() {
                editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
            }
        }
    }

    func updateNSView(_ box: InteractionInputBox, context: Context) {
        context.coordinator.parent = self
        let field = box.field
        if field.stringValue != text { field.stringValue = text }
        field.font = Typography.shared.font(size: 13)
        field.textColor = NSColor(theme.text)
        field.isEnabled = context.environment.isEnabled
        field.placeholderAttributedString = NSAttributedString(string: prompt, attributes: [
            .font: Typography.shared.font(size: 13), .foregroundColor: NSColor(theme.muted)])
        field.setAccessibilityLabel(prompt)
        if let focusRequest, focusRequest != context.coordinator.lastFocusRequest, field.isEnabled {
            context.coordinator.lastFocusRequest = focusRequest
            requestFocus(box, enteringFromComposer: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InteractionTextInput
        var lastFocusRequest: UUID?
        init(_ parent: InteractionTextInput) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.pageDown(_:)),
                 #selector(NSResponder.scrollPageDown(_:)):
                parent.submit()
            case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)): parent.previous()
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
                guard !textView.hasMarkedText(), let returnFocus = parent.returnFocus else { return false }
                if NSApp?.currentEvent?.isARepeat != true { returnFocus() }
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}

/// The box owns its padding so clicks beside the single-line field still focus it.
final class InteractionInputBox: NSView {
    let field = NSTextField()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            field.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseDown(with event: NSEvent) {
        guard field.isEnabled else { return }
        window?.makeFirstResponder(field)
        field.selectText(nil)
    }
}
