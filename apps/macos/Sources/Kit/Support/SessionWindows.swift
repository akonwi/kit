import AppKit
import SwiftUI

/// The value that identifies a session window. Its sessions live in the
/// window's model, so restoring the value restores the window's tabs.
struct SessionWindowRequest: Codable, Hashable {
    var windowID: UUID
}

/// Owns live window models, restoration intent, and the servers every window
/// shares. Each window owns its session tabs; a session is shown in at most
/// one tab across windows.
@MainActor
final class SessionWindowRegistry: NSObject {
    private final class WeakModel {
        weak var value: SessionWindowModel?
        init(_ value: SessionWindowModel) { self.value = value }
    }
    private var models: [UUID: WeakModel] = [:]
    let restoration: WindowRestorationStore
    let servers: ServerDirectory
    /// The sidebar layout last set in any window, for windows without their own.
    let sidebarDefaults: SessionSidebarDefaults
    var terminating = false
    private var restored = false
    /// Whether the saved windows restoration asked for have opened.
    private var restorationFinished = false
    /// Called once the windows saved at the last quit have opened.
    var onRestored: (() -> Void)?
    /// Opens a session window, as SwiftUI's `openWindow` does. A window
    /// sets it when it appears.
    var openWindow: ((SessionWindowRequest) -> Void)?
    /// How long opening a local page waits for windows to restore and
    /// their sessions to connect.
    var localPageWait: Duration = .seconds(10)
    /// Local pages waiting for a session to show them.
    private var pendingLocalPages: [URL] = []
    /// Tells the person no session can show a local page; tests replace it.
    var noteNoSession: @MainActor ([URL], NSWindow?) -> Void = SessionWindowRegistry.noteNoSession
    /// Forgets deleted sessions from restoration.
    private nonisolated(unsafe) var deletionObserver: (any NSObjectProtocol)?

    init(restoration: WindowRestorationStore = WindowRestorationStore(), servers: ServerDirectory = .inert(),
         sidebarDefaults: SessionSidebarDefaults = SessionSidebarDefaults()) {
        self.restoration = restoration
        self.servers = servers
        self.sidebarDefaults = sidebarDefaults
        super.init()
        servers.serverRenamed = { [weak self] name, newName in
            for model in self?.liveModels ?? [] { model.serverRenamed(from: name, to: newName) }
        }
        servers.serverRemoved = { [weak self] name in
            for model in self?.liveModels ?? [] { model.serverRemoved(name) }
        }
        servers.openTabs = { [weak self] name in
            (self?.liveModels ?? []).reduce(0) { count, model in
                count + model.tabs.filter { !$0.isLauncher && $0.identity.server == name }.count
            }
        }
        servers.busyTerminals = { [weak self] name in
            (self?.liveModels ?? []).reduce(0) { count, model in
                count + model.tabs.filter { $0.identity.server == name }.reduce(0) { $0 + ($1.store?.busyTerminals.count ?? 0) }
            }
        }
        // A server is asked about the sessions the windows show or will
        // restore, which outlast the app (ADR 0089).
        servers.knownSessions = { [weak self] name in
            guard let self else { return [] }
            let shown = self.liveModels.flatMap { $0.tabs.filter { !$0.isLauncher }.map(\.identity) }
            return (self.restoration.sessions + shown).filter { $0.server == name }.map(\.session)
        }
        deletionObserver = NotificationCenter.default.addObserver(forName: .kitSessionDeleted, object: nil, queue: .main) { [weak self] note in
            guard let identity = note.object as? SessionIdentity else { return }
            MainActor.assumeIsolated { self?.restoration.forget(identity) }
        }
    }

    deinit {
        if let deletionObserver { NotificationCenter.default.removeObserver(deletionObserver) }
    }

    var liveModels: [SessionWindowModel] {
        models = models.filter { $0.value.value != nil }
        return models.values.compactMap(\.value)
    }

    /// The frontmost window with a model matching `include`, by window order.
    func frontmost(where include: (SessionWindowModel) -> Bool = { _ in true }) -> SessionWindowModel? {
        let order = NSApp.orderedWindows
        return liveModels.filter { $0.window != nil && include($0) }.min { lhs, rhs in
            (lhs.window.flatMap { order.firstIndex(of: $0) } ?? .max) < (rhs.window.flatMap { order.firstIndex(of: $0) } ?? .max)
        }
    }

    /// The window to open when SwiftUI asks for one without a value.
    func defaultRequest() -> SessionWindowRequest {
        let live = Set(liveModels.map(\.id))
        let saved = restoration.windows.first { !live.contains($0.id) }
        return SessionWindowRequest(windowID: saved?.id ?? UUID())
    }

    /// Returns the window's model, seeded from restoration intent.
    func model(for request: SessionWindowRequest) -> SessionWindowModel {
        if let model = models[request.windowID]?.value { return model }
        let saved = restoration.window(request.windowID)
        let model = SessionWindowModel(id: request.windowID, servers: servers, sessions: saved?.sessions ?? [], selected: saved?.selected,
                                       layouts: saved?.layouts ?? [:], collapsed: saved?.collapsed ?? [],
                                       titles: saved?.titles ?? [:], sidebar: saved?.sidebar ?? sidebarDefaults.load(), sidebarOrder: saved?.sidebarOrder ?? [])
        model.onChange = { [weak self] in self?.capture($0) }
        model.onSidebarChange = { [sidebarDefaults] in sidebarDefaults.save($0) }
        model.showsElsewhere = { [weak self, weak model] identity in
            guard let self else { return false }
            let live = self.liveModels
            if live.contains(where: { $0 !== model && $0.tab(for: identity) != nil }) { return true }
            // A saved window not yet restored will show its sessions.
            let shown = Set(live.map(\.id))
            return self.restoration.windows.contains { window in
                window.id != model?.id && !shown.contains(window.id) && window.sessions.contains(identity)
            }
        }
        models[request.windowID] = WeakModel(model)
        return model
    }

    /// Opens saved windows that SwiftUI did not restore itself.
    func restoreRemaining(open: @escaping (SessionWindowRequest) -> Void) {
        guard !restored else { return }
        restored = true
        Task { @MainActor in
            // Let natively restored scenes create their models first.
            try? await Task.sleep(for: .milliseconds(300))
            guard !terminating else { return }
            let live = Set(liveModels.map(\.id))
            let requested = restoration.windows.map(\.id).filter { !live.contains($0) }
            for id in requested { open(SessionWindowRequest(windowID: id)) }
            // Restoration is done once the windows asked for have their
            // models, or after a few seconds for one that never opens.
            for _ in 0..<50 where !Set(requested).isSubset(of: liveModels.map(\.id)) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            restorationFinished = true
            onRestored?()
        }
    }

    /// Records a window's tabs, their tile layouts and titles, and its
    /// sidebar and collapsed families as restoration intent.
    func capture(_ model: SessionWindowModel) {
        guard !terminating else { return }
        restoration.update(.init(id: model.id, sessions: model.sessions, selected: model.selectedSession,
                                 layouts: model.layouts, collapsed: model.collapsed, titles: model.titles,
                                 sidebar: model.sidebar, sidebarOrder: model.sidebarOrder))
    }

    /// Records every window's intent before quitting, including layout
    /// changes still waiting and titles learned since the last change.
    func captureBeforeQuit() {
        for model in liveModels {
            model.captureLayouts()
            capture(model)
        }
    }

    /// Attaches a model to its window. A second window for the same model,
    /// as a native restoration can create, is closed.
    func attach(_ model: SessionWindowModel, to window: NSWindow) {
        if let existing = model.window, existing !== window, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            window.close()
            return
        }
        guard model.window !== window else { return }
        LaunchMetrics.mark(.firstWindow)
        model.window = window
        model.trafficLights = TrafficLightPlacement(window: window)
        // The close button asks first if closing would end running commands.
        if let close = window.standardWindowButton(.closeButton) {
            close.target = self
            close.action = #selector(closeButtonClicked(_:))
        }
        window.tabbingMode = .disallowed
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged(_:)), name: name, object: window)
        }
        model.isFocused = window.isKeyWindow
        model.tabHints.attach(to: window)
        capture(model)
    }

    @objc private func closeButtonClicked(_ sender: NSButton) {
        guard let window = sender.window else { return }
        let busy = liveModels.first { $0.window === window }?.busyTerminals ?? []
        TerminalCloseConfirmation.confirm(busy, scope: .window, in: window) { [weak window] in
            window?.close()
        }
    }

    @objc private func windowKeyChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let model = liveModels.first(where: { $0.window === window }) else { return }
        model.isFocused = window.isKeyWindow
        if !window.isKeyWindow { model.tabHints.windowResignedKey() }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let model = liveModels.first(where: { $0.window === window }) else { return }
        NotificationCenter.default.removeObserver(self, name: nil, object: window)
        model.closeAll()
        model.tabHints.detach()
        model.window = nil
        model.trafficLights = nil
        models[model.id] = nil
        // Quitting keeps open windows for the next launch; closing forgets.
        if !terminating { restoration.remove(model.id) }
    }

    /// Shows local pages Finder asked Kit to open, in browser tabs beside
    /// the conversation of the selected session in the frontmost window
    /// that shows one. At launch, it waits for windows to restore and their
    /// sessions to connect. Without a session to show them, Kit comes
    /// forward, opening a window if none is open, and says so.
    func openLocalPages(_ urls: [URL]) {
        let urls = urls.filter(BrowserAddress.isLocalFile)
        guard !urls.isEmpty, !terminating else { return }
        NSApp.activate()
        // Requests that arrive while one waits join it, so they open one
        // window at most and go to the same session.
        let waiting = !pendingLocalPages.isEmpty
        pendingLocalPages += urls
        guard !waiting else { return }
        if liveModels.isEmpty { openWindow?(defaultRequest()) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = ContinuousClock.now + self.localPageWait
            while self.waitingForSessions, !self.terminating, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            let urls = self.pendingLocalPages
            self.pendingLocalPages = []
            guard !self.terminating else { return }
            guard let model = self.frontmost(where: { $0.selectedTab.store != nil }),
                  let store = model.selectedTab.store else {
                self.noteNoSession(urls, self.frontmost()?.window)
                return
            }
            model.window?.makeKeyAndOrderFront(nil)
            for url in urls { store.ui.workspace.openBrowser(url, beside: .conversation) }
        }
    }

    /// Whether a session may soon be ready to show a page: windows are
    /// still restoring, or a window's selected session hasn't connected.
    private var waitingForSessions: Bool {
        let live = liveModels
        guard restorationFinished, !live.isEmpty else { return true }
        guard !live.contains(where: { $0.selectedTab.store != nil }) else { return false }
        return live.contains { !$0.selectedTab.isLauncher && $0.selectedTab.store == nil }
    }

    private static func noteNoSession(_ urls: [URL], _ window: NSWindow?) {
        let alert = NSAlert()
        let name = urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : "these files"
        alert.messageText = "Open a session to view \(name)"
        alert.informativeText = "Pages open beside a session’s conversation. Open a session, then open the file again."
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// Shows a session: focuses its tab in whichever window has it, or opens
    /// it as a tab in `source`.
    func open(_ identity: SessionIdentity, from source: SessionWindowModel) {
        guard !terminating, !identity.session.isEmpty else { return }
        if let owner = liveModels.first(where: { $0.tab(for: identity) != nil }), owner !== source {
            owner.open(identity)
            owner.window?.makeKeyAndOrderFront(nil)
            return
        }
        source.open(identity)
    }
}

/// Reports the hosting window to its model's registry.
struct SessionWindowAttachment: NSViewRepresentable {
    let registry: SessionWindowRegistry
    let model: SessionWindowModel

    func makeNSView(context: Context) -> WindowProbe { WindowProbe() }
    func updateNSView(_ view: WindowProbe, context: Context) {
        view.configure = { [registry, model] window in registry.attach(model, to: window) }
        view.scheduleConfiguration()
    }

    final class WindowProbe: NSView {
        var configure: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleConfiguration()
        }
        func scheduleConfiguration() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window else { return }
                configure?(window)
            }
        }
    }
}
