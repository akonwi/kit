import AppKit
import SwiftUI

/// A browser tab's pane: a toolbar with navigation, the address field,
/// Annotate, Copy Address, and Open in default browser over the page. The page draws with its own
/// colours; a page that can't load shows Kit's message instead.
///
/// A mouse's back and forward buttons step through the tab's history
/// anywhere in the pane: the page takes them itself, and the toolbar and
/// Kit's failure message pass them to the tab.
///
/// The pane draws only while its tab is on screen. A hidden tab's page stays
/// loaded in its engine but out of the window, so showing a session with
/// many browser tabs builds and attaches only the ones in view.
struct BrowserPane: View {
    @Environment(\.mica) private var theme
    /// The session's server can't take comments now: the page works, and
    /// an annotation underway waits, as it was, until the server is back.
    @Environment(\.sessionReadOnly) private var readOnly
    let workspace: WorkspaceState
    let tab: BrowserTab
    /// Puts a finished annotation in the session's composer.
    var attach: (BrowserElementAnnotation) -> Void = { _ in }
    /// What the address field holds while it's edited. A blank tab keeps
    /// it while hidden.
    @State private var draft = ""
    @State private var showingScreenshot = false
    var attachScreenshot: (BrowserScreenshot) -> String? = { _ in "Can’t attach screenshots here." }
    private var pane: WorkspacePane { .browser(tab.id) }

    var body: some View {
        if workspace.isVisible(pane) {
            content
        } else {
            Color.clear
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            BrowserToolbar(workspace: workspace, tab: tab, draft: $draft, showingScreenshot: $showingScreenshot,
                           attachScreenshot: attachScreenshot)
                .overlay { MouseHistoryButtons(tab: tab).accessibilityHidden(true) }
            if tab.annotation != nil {
                BrowserAnnotationStrip(added: workspace.browserAnnotations.items.count) { tab.stopAnnotating() }
            }
            if let screenshot = tab.screenshot {
                BrowserScreenshotStrip(session: screenshot, capture: { capture(.viewport) }, cancel: cancelCapture)
            }
            ZStack {
                theme.surface
                if tab.url != nil {
                    LiveViewHost(view: tab.view)
                        .opacity(tab.failure == nil ? 1 : 0)
                        .allowsHitTesting(tab.failure == nil)
                        .accessibilityHidden(tab.failure != nil)
                        .workspaceFocusTarget(pane, when: tab.failure == nil)
                    if let annotation = tab.annotation, tab.failure == nil {
                        BrowserAnnotationOverlay(session: annotation, page: tab.view, attach: attach) { tab.stopAnnotating() }
                            .disabled(readOnly).allowsHitTesting(!readOnly)
                    }
                    if let screenshot = tab.screenshot, tab.failure == nil {
                        BrowserScreenshotOverlay(session: screenshot, page: tab.view, capture: capture, cancel: cancelCapture)
                    }
                    AgentPointerOverlay(pointer: tab.failure == nil ? tab.agentPointer : nil)
                }
                if let failure = tab.failure {
                    BrowserFailureView(failure: failure) { tab.reload() }
                        .overlay { MouseHistoryButtons(tab: tab).accessibilityHidden(true) }
                }
            }
        }
        .onChange(of: tab.screenshot != nil) { _, active in
            if active { showingScreenshot = false }
        }
        .onDisappear {
            tab.cancelScreenshot()
            showingScreenshot = false
        }
    }

    private func capture(_ target: BrowserScreenshotSession.Target) {
        Task {
            guard await tab.captureScreenshot(target) else { return }
            // The capture pointer view is about to disappear. Leave a valid
            // responder in the parent before the result card takes focus.
            let page = tab.view
            page.window?.makeFirstResponder(page)
            showingScreenshot = true
        }
    }

    private func cancelCapture() {
        tab.cancelScreenshot()
        let page = tab.view
        page.window?.makeFirstResponder(page)
    }
}

private struct BrowserToolbar: View {
    @Environment(\.mica) private var theme
    /// The session's server can't take comments now; the page still works.
    @Environment(\.sessionReadOnly) private var readOnly
    let workspace: WorkspaceState
    let tab: BrowserTab
    @Binding var draft: String
    @Binding var showingScreenshot: Bool
    let attachScreenshot: (BrowserScreenshot) -> String?
    @State private var screenshotPopover = AnchoredPopover()
    @State private var screenshotAnchor = ComposerPickerAnchor()
    @FocusState private var addressFocused: Bool
    /// The copy of the address the field is confirming; 0 when none.
    @State private var confirmedCopy = 0
    private var copied: Bool { confirmedCopy != 0 }

    /// Opens the page in the default web browser: a local file too, rather
    /// than in its default app, which may not be a browser.
    static func openInDefaultBrowser(_ url: URL) {
        guard BrowserAddress.isLocalFile(url), let web = URL(string: "https://example.com"),
              let browser = NSWorkspace.shared.urlForApplication(toOpen: web) else {
            NSWorkspace.shared.open(url)
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration())
    }

    var body: some View {
        let page = tab.page
        HStack(spacing: 2) {
            BrowserToolbarButton(icon: .caretLeft, help: "Back") { tab.goBack() }
                .disabled(!page.canGoBack)
            BrowserToolbarButton(icon: .caretRight, help: "Forward") { tab.goForward() }
                .disabled(!page.canGoForward)
            if tab.loading {
                BrowserToolbarButton(icon: .x, size: 13, help: "Stop") { tab.stop() }
            } else {
                BrowserToolbarButton(icon: .arrowClockwise, size: 13, help: "Reload") { tab.reload() }
                    .disabled(tab.url == nil)
            }
            address.padding(.leading, 6)
            BrowserToolbarButton(icon: .cursorClick, help: tab.annotation == nil ? "Annotate" : "Stop Annotating",
                                 active: tab.annotation != nil) { tab.toggleAnnotating() }
                .disabled(!tab.canAnnotate || (readOnly && tab.annotation == nil))
                .padding(.leading, 2)
            screenshotButton
            BrowserToolbarButton(icon: .copy, size: 13, help: "Copy Address") { tab.copyAddress() }
                .disabled(tab.copyableAddress == nil)
            BrowserToolbarButton(icon: .arrowSquareOut, help: "Open in Default Browser") {
                if let url = tab.url { Self.openInDefaultBrowser(url) }
            }
            .disabled(tab.url.map(BrowserAddress.isBrowsable) != true)
        }
        .padding(.horizontal, 8)
        .frame(height: 38)
        .overlay(alignment: .bottom) { Rule() }
        .overlay(alignment: .bottomLeading) {
            if tab.loading {
                GeometryReader { geometry in
                    Rectangle().fill(theme.accent)
                        .frame(width: geometry.size.width * max(0.05, min(1, page.progress)), height: 2)
                        .animation(.easeOut(duration: 0.2), value: page.progress)
                }
                .frame(height: 2)
                .offset(y: 1)
                .accessibilityLabel("Loading")
                .accessibilityValue("\(Int(page.progress * 100)) percent")
            }
        }
        .task(id: tab.addressFocusRequest) {
            // A toolbar shown again doesn't repeat a request it answered.
            guard tab.takeAddressFocusRequest() else { return }
            // Let the new tab's field mount before it takes the keyboard.
            try? await Task.sleep(for: .milliseconds(50))
            addressFocused = true
        }
        // A copy made while the toolbar shows is confirmed, and another
        // starts the confirmation again; one made while hidden isn't.
        .onChange(of: tab.addressCopies) { _, copies in confirmedCopy = copies }
        .task(id: confirmedCopy) {
            guard confirmedCopy != 0 else { return }
            try? await Task.sleep(for: BrowserTab.copyConfirmation)
            guard !Task.isCancelled else { return }
            confirmedCopy = 0
        }
    }

    private var screenshotButton: some View {
        BrowserToolbarButton(icon: .camera, help: "Screenshot", active: tab.screenshot != nil || showingScreenshot) {
            if tab.screenshot != nil {
                tab.cancelScreenshot()
                tab.view.window?.makeFirstResponder(tab.view)
            } else if tab.lastScreenshot != nil {
                // Clicking the anchor can resign the panel's key window before the button runs.
                if let closed = screenshotPopover.closedAt, Date().timeIntervalSince(closed) < 0.3 { return }
                showingScreenshot.toggle()
            } else {
                tab.startScreenshot()
            }
        }
        .disabled(!tab.canScreenshot && tab.lastScreenshot == nil)
        .background(ComposerPickerAnchorView(anchor: screenshotAnchor))
        .onChange(of: showingScreenshot) { _, showing in
            if showing { showScreenshot() } else { screenshotPopover.dismiss() }
        }
        .onChange(of: readOnly) { _, readOnly in if readOnly { showingScreenshot = false } }
        .onDisappear { screenshotPopover.dismiss() }
    }

    private func showScreenshot() {
        guard let frame = screenshotAnchor.screenFrame, let window = screenshotAnchor.view?.window,
              let result = tab.lastScreenshot, let image = result.screenshot else {
            showingScreenshot = false
            return
        }
        let content = BrowserScreenshotPopover(session: result, image: image, attach: attachScreenshot,
                                               attachDisabled: readOnly, tab: tab) {
            screenshotPopover.dismiss()
            tab.startScreenshot()
        }
        .background(theme.raised)
        .popoverCard(theme)
        screenshotPopover.show(anchor: frame, parent: window, edge: .below, alignment: .trailing, content: content) {
            showingScreenshot = false
        }
    }

    /// At rest the field shows the host, then the rest of the address in
    /// muted text. Editing shows the whole address, selected.
    private var address: some View {
        ZStack(alignment: .leading) {
            TextField("", text: $draft,
                      prompt: tab.url == nil ? Text("Enter address").foregroundStyle(theme.strongBorder) : nil)
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(.kit(size: 12))
                .foregroundStyle(theme.text)
                .focused($addressFocused)
                .onSubmit(submit)
                .onExitCommand(perform: cancel)
                .workspaceFocusTarget(.browser(tab.id), when: tab.url == nil || tab.failure != nil)
                .accessibilityLabel("Address")
                .accessibilityValue(tab.url?.absoluteString ?? "")
            if !addressFocused, let url = tab.url {
                let parts = BrowserAddress.display(url)
                (Text(parts.host).foregroundColor(theme.text) + Text(parts.rest).foregroundColor(theme.muted))
                    .font(.kit(size: 12))
                    .lineLimit(1).truncationMode(.tail)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .padding(.trailing, copied ? 70 : 0)
            }
        }
        .overlay(alignment: .trailing) {
            if copied {
                HStack(spacing: 4) {
                    IconView(.check, size: 11)
                    Text("Copied").font(.kit(size: 11))
                }
                .foregroundStyle(theme.muted)
                .padding(.leading, 8)
                .background(theme.raised)
                .allowsHitTesting(false)
                .transition(.opacity)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Address copied")
            }
        }
        .animation(.easeOut(duration: 0.15), value: copied)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 26, maxHeight: 26)
        .background(theme.raised, in: RoundedRectangle(cornerRadius: 3))
        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(addressFocused ? theme.accent : theme.border))
        .contentShape(Rectangle())
        .onTapGesture { addressFocused = true }
        .onChange(of: addressFocused) { _, focused in
            if focused {
                if let url = tab.url { draft = url.absoluteString }
                // Select the address so typing replaces it.
                DispatchQueue.main.async { NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil) }
            } else if tab.url != nil {
                draft = ""
            }
        }
        // Hiding the tab ends an edit, as leaving the field does.
        .onDisappear { if tab.url != nil { draft = "" } }
    }

    private func submit() {
        tab.navigate(draft)
        // A page that loads takes the keyboard; text that isn't an address stays to be fixed.
        guard tab.failure?.retry != nil || (tab.failure == nil && tab.url != nil) else { return }
        draft = ""
        focusPage()
    }

    private func cancel() {
        guard tab.url != nil else { draft = ""; return }
        draft = ""
        focusPage()
    }

    private func focusPage() {
        addressFocused = false
        let view = tab.view
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
    }
}

/// Takes a mouse's back and forward buttons over Kit's own parts of a
/// browser pane, for its tab to step through its history when released.
/// AppKit hits it only while one of those buttons is being sent, so every
/// other press, the wheel, and the pointer reach the controls under it,
/// and a panel over it takes the buttons itself.
private struct MouseHistoryButtons: NSViewRepresentable {
    let tab: BrowserTab

    func makeNSView(context: Context) -> Region { Region() }
    func updateNSView(_ region: Region, context: Context) { region.tab = tab }

    final class Region: NSView {
        weak var tab: BrowserTab?
        /// The back or forward button pressed over the region, until released.
        private var pressed: Int?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, [.otherMouseDown, .otherMouseUp, .otherMouseDragged].contains(event.type),
                  BrowserHistoryStep(mouseButton: event.buttonNumber) != nil else { return nil }
            return super.hitTest(point)
        }

        override func otherMouseDown(with event: NSEvent) { pressed = event.buttonNumber }

        override func otherMouseUp(with event: NSEvent) {
            guard pressed == event.buttonNumber, let step = BrowserHistoryStep(mouseButton: event.buttonNumber) else { return }
            pressed = nil
            tab?.take(step)
        }

        override func otherMouseDragged(with event: NSEvent) {}
    }
}

/// A 26 pt toolbar button. Disabled buttons dim.
private struct BrowserToolbarButton: View {
    @Environment(\.mica) private var theme
    @Environment(\.isEnabled) private var enabled
    let icon: Icon
    var size: CGFloat = 14
    let help: String
    /// Lit in the accent while the mode it toggles is on.
    var active = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            IconView(icon, size: size)
                .foregroundStyle(active ? theme.accent : enabled ? theme.text : theme.muted)
                .frame(width: 26, height: 26)
                .background(active ? theme.accent.opacity(0.16) : hovering && enabled ? theme.hover : .clear,
                            in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Kit's message for a page that can't load or an address that isn't one.
struct BrowserFailureView: View {
    @Environment(\.mica) private var theme
    let failure: BrowserFailure
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                IconView(.warningCircle, size: 16).foregroundStyle(theme.danger)
                Text(failure.title)
                    .font(.kit(size: 15, weight: .semibold))
                    .foregroundStyle(theme.text)
            }
            Text(failure.detail)
                .font(.kit(size: 13))
                .foregroundStyle(theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if failure.retry != nil {
                Button(action: retry) {
                    Text("Try again")
                        .font(.kit(size: 12, weight: .medium))
                        .foregroundStyle(theme.text)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(theme.raised, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(theme.border))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 64)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(theme.surface)
        .accessibilityElement(children: .contain)
    }
}
