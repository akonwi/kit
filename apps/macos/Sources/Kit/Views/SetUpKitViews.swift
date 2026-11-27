import AppKit
import SwiftUI

/// The Set up Kit checklist's two items, as the first-launch sheet and
/// Settings › Servers both show them (ADR 0076).
struct SetUpKitChecklist: View {
    @Environment(\.mica) private var theme
    let model: SetUpKitModel

    var body: some View {
        VStack(spacing: 0) {
            if let server = model.serverItem {
                serverRow(server)
            }
            if let command = model.commandItem {
                Rule()
                commandRow(command)
            }
        }
        .background(theme.raised)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) }
    }

    private func serverRow(_ item: SetUpKitServerItem) -> some View {
        SetUpKitRow(mark: item.mark, title: item.title, detail: item.detail, note: item.note,
                    actionsBelow: item.actionsBelow) {
            ForEach(item.actions, id: \.self) { action in
                switch action {
                case .restartNow:
                    Button("Restart Now…") { model.confirmingRestart = true }
                        .buttonStyle(FormButtonStyle(fill: .primary))
                case .cancelRestart:
                    Button("Cancel") { model.confirmingRestart = false }
                        .buttonStyle(FormButtonStyle()).keyboardShortcut(.cancelAction)
                case .confirmRestart:
                    Button("Restart") { Task { await model.restartServer() } }
                        .buttonStyle(FormButtonStyle(fill: .primary))
                case .openLog:
                    Button("Open Server Log") { if let log = model.server.included?.log { NSWorkspace.shared.open(log) } }
                        .buttonStyle(FormButtonStyle())
                case .tryAgain:
                    Button("Try Again") { Task { await model.server.tryAgain() } }
                        .buttonStyle(FormButtonStyle(fill: .primary))
                }
            }
        }
        // The busy count is read again while the restart asks.
        .task(id: model.confirmingRestart) { if model.confirmingRestart { await model.server.refresh() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Server")
    }

    private func commandRow(_ item: SetUpKitCommandItem) -> some View {
        SetUpKitRow(mark: item.mark, title: item.title, detail: item.detail, note: item.note, path: item.path, output: item.output,
                    command: item.command, actionsBelow: item.actionsBelow) {
            ForEach(item.actions, id: \.self) { action in
                switch action {
                case .perform(let title):
                    Button(title) { confirmAndPerform(model) }
                        .buttonStyle(FormButtonStyle(fill: .primary))
                case .copyCommand:
                    Button("Copy Command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.command ?? "", forType: .string)
                    }
                    .buttonStyle(FormButtonStyle())
                case .checkAgain:
                    Button("Check Again") { Task { await model.check() } }
                        .buttonStyle(FormButtonStyle(fill: .primary))
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Command line")
    }
}

/// Asks before the Command line item's action, listing the command it
/// runs, the link it makes, and the line it adds to which profile, then
/// carries it out.
@MainActor
func confirmAndPerform(_ model: SetUpKitModel) {
    guard let plan = model.plan, let places = model.places else { return }
    let alert = NSAlert()
    alert.messageText = plan.confirmationTitle
    alert.informativeText = plan.confirmationMessage(places)
    alert.accessoryView = SetUpKitConfirmation.accessory(plan.confirmationLines(places))
    alert.addButton(withTitle: plan.confirmationButton)
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    Task { await model.perform(plan) }
}

enum SetUpKitConfirmation {
    /// The lines an action changes, in monospace, which can be selected
    /// and copied.
    @MainActor static func accessory(_ lines: [String]) -> NSView {
        let field = NSTextField(wrappingLabelWithString: lines.joined(separator: "\n"))
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        field.isSelectable = true
        field.preferredMaxLayoutWidth = 280
        field.frame.size = field.fittingSize
        return field
    }
}

/// One checklist item: its mark, what it found, and its actions.
private struct SetUpKitRow<Actions: View>: View {
    @Environment(\.mica) private var theme
    let mark: SetUpKitMark
    let title: String
    let detail: String
    var note: String?
    var path: String?
    var output: String?
    var command: String?
    var actionsBelow = false
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            markView.frame(width: 14, height: 18)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.kit(size: 13, weight: .semibold))
                            .foregroundStyle(mark == .failed ? theme.danger : theme.text)
                        if !detail.isEmpty {
                            Text(detail).font(.kit(size: 12)).foregroundStyle(theme.text)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let path {
                            Text(path).font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
                                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        }
                        if let note {
                            Text(note).font(.kit(size: 12)).foregroundStyle(theme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !actionsBelow { HStack(spacing: 8) { actions() }.fixedSize() }
                }
                if let output { box(output, raised: false) }
                if let command { box(command, raised: true) }
                if actionsBelow {
                    HStack(spacing: 8) {
                        Spacer()
                        actions()
                    }
                }
            }
        }
        .padding(14)
    }

    @ViewBuilder private var markView: some View {
        switch mark {
        case .open:
            Circle().strokeBorder(theme.warning, lineWidth: 1.5).frame(width: 11, height: 11)
        case .working:
            KitSpinner()
        case .failed:
            Circle().fill(theme.danger).frame(width: 11, height: 11)
        case .done:
            IconView(.checkCircle, size: 13).foregroundStyle(theme.success)
        }
    }

    private func box(_ text: String, raised: Bool) -> some View {
        Text(text).font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.text)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(raised ? theme.frame : theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay { if !raised { RoundedRectangle(cornerRadius: 3).strokeBorder(theme.border) } }
    }
}

/// The checklist as a sheet, shown once per installation over the main
/// window after its restored windows have opened.
struct SetUpKitSheet: View {
    @Environment(\.mica) private var theme
    let model: SetUpKitModel
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Set up Kit").font(.kit(size: 17, weight: .semibold))
                Text("Kit for Mac includes the Kit server and the kit command, and keeps them up to date. \(model.summary)")
                    .foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            SetUpKitChecklist(model: model)
            HStack {
                if model.open {
                    Text("This stays in Settings › Servers until it’s done.").font(.kit(size: 12)).foregroundStyle(theme.muted)
                    Spacer()
                    Button("Later", action: dismiss).buttonStyle(FormButtonStyle()).keyboardShortcut(.cancelAction)
                } else {
                    Spacer()
                    Button("Done", action: dismiss).buttonStyle(FormButtonStyle(fill: .primary)).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 560)
        .background(theme.surface)
    }
}

/// Shows the checklist sheet over this window when it is key, once
/// restored windows have opened and the selected tab isn't still opening
/// its session.
struct SetUpKitPresenter: ViewModifier {
    @Environment(\.controlActiveState) private var activeState
    let model: SetUpKitModel
    let theme: MicaTheme
    /// Nothing else, such as first run or a session being restored, is in
    /// the window's way.
    let windowSettled: Bool
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $shown) {
                SetUpKitSheet(model: model) {
                    model.sheetDismissed()
                    shown = false
                }
                .environment(\.mica, theme)
                .onDisappear { model.sheetClosed() }
            }
            .onChange(of: model.sheetPending && windowSettled && activeState == .key, initial: true) { _, ready in
                guard ready, !shown, model.claimSheet() else { return }
                shown = true
            }
    }
}

/// The checklist in Settings › Servers, while either item needs the user.
struct SetUpKitSection: View {
    @Environment(\.mica) private var theme
    let model: SetUpKitModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Set up Kit").font(.kit(size: 13, weight: .semibold))
                Text(model.summary).font(.kit(size: 12)).foregroundStyle(theme.muted)
            }
            SetUpKitChecklist(model: model)
        }
    }
}
