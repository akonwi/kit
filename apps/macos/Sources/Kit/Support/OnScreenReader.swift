import AppKit
import SwiftUI

/// Whether a workspace pane is shown, read where it's needed so a view
/// follows its pane being hidden or shown. A hidden pane stays built,
/// transparent, so its views can't tell by themselves.
struct PaneVisibility {
    let workspace: WorkspaceState
    let pane: WorkspacePane

    @MainActor var isVisible: Bool { workspace.isVisible(pane) }
}

extension EnvironmentValues {
    /// The visibility of the pane holding the view, where it's known.
    @Entry var paneVisibility: PaneVisibility? = nil
}

/// Reports whether the view it backs can be seen: in a window that isn't
/// fully covered or minimized, and not scrolled out of any enclosing
/// AppKit scroll view, such as the transcript's table.
struct OnScreenReader: NSViewRepresentable {
    let changed: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> OnScreenView {
        let view = OnScreenView()
        view.changed = changed
        return view
    }

    func updateNSView(_ view: OnScreenView, context: Context) {
        view.changed = changed
    }

    static func dismantleNSView(_ view: OnScreenView, coordinator: ()) {
        view.stopObserving()
        view.changed = nil
    }
}

final class OnScreenView: NSView {
    var changed: (@MainActor (Bool) -> Void)?
    private var reported: Bool?
    private var observers: [NSObjectProtocol] = []
    /// Whether a report is waiting for the next turn of the main actor.
    private var scheduled = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observe()
        update()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        observe()
        update()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        update()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        update()
    }

    /// Whether any of the view shows now.
    var isOnScreen: Bool {
        guard let window, window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor else { return false }
        return !visibleRect.isEmpty
    }

    /// Reports a change on the next turn of the main actor, never while
    /// AppKit or SwiftUI is laying the view out, checking again then.
    func update() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduled = false
                let visible = self.isOnScreen
                guard visible != self.reported, let changed = self.changed else { return }
                self.reported = visible
                changed(visible)
            }
        }
    }

    func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    /// Watches the window's occlusion and size, and the scrolling of every
    /// clip view above this one.
    private func observe() {
        stopObserving()
        guard let window else { return }
        watch(NSWindow.didChangeOcclusionStateNotification, of: window)
        watch(NSWindow.didResizeNotification, of: window)
        var ancestor = superview
        while let view = ancestor {
            if let clip = view as? NSClipView {
                clip.postsBoundsChangedNotifications = true
                watch(NSView.boundsDidChangeNotification, of: clip)
                watch(NSView.frameDidChangeNotification, of: clip)
            }
            ancestor = view.superview
        }
    }

    private func watch(_ name: Notification.Name, of object: AnyObject) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        })
    }
}
