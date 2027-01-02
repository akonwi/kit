import AppKit
import Observation
import SwiftUI

/// Observable bridge for the find bar in `TaskLogPane`, backed by
/// `libghostty-vt`'s native full-scrollback `GhosttySearch`.
@MainActor @Observable
public final class TaskTerminalSearchController {
    public var isPresented = false
    public var query = ""
    public private(set) var focusRequest: UInt64 = 0
    public private(set) var state = VtSearchState.empty
    @ObservationIgnored weak var view: TerminalVtView?

    public init() {}

    public func open() {
        isPresented = true
        focusRequest &+= 1
        if !query.isEmpty {
            state = view?.search(for: query) ?? .empty
        }
    }

    public func close() {
        isPresented = false
        query = ""
        state = .empty
        view?.clearSearch()
    }

    public func updateQuery(_ value: String) {
        query = value
        state = view?.search(for: value) ?? .empty
    }

    public func next() {
        guard !query.isEmpty else { return }
        state = view?.searchNext() ?? .empty
    }

    public func previous() {
        guard !query.isEmpty else { return }
        state = view?.searchPrevious() ?? .empty
    }

    public func useSelection() {
        guard let text = view?.grid?.selectedText(), !text.isEmpty else { return }
        isPresented = true
        focusRequest &+= 1
        updateQuery(text)
    }

    func syncState(_ next: VtSearchState) {
        if state != next {
            state = next
        }
    }

    public var countLabel: String {
        guard !query.isEmpty else { return "" }
        guard state.total > 0 else { return "No matches" }
        let current = (state.selectedIndex ?? 0) + 1
        return "\(current) of \(state.total)"
    }
}

/// A background task's log in a terminal grid, with no process behind it.
public struct TaskTerminalView: View {
    let follower: TaskLogByteFollower
    let search: TaskTerminalSearchController
    let theme: TerminalTheme
    let fontFamily: String
    let fontSize: CGFloat
    let accessibilityLabel: String

    public init(follower: TaskLogByteFollower, search: TaskTerminalSearchController, theme: TerminalTheme,
                fontFamily: String, fontSize: CGFloat, accessibilityLabel: String) {
        self.follower = follower
        self.search = search
        self.theme = theme
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        TaskTerminalGrid(follower: follower, search: search, theme: theme, fontFamily: fontFamily,
                         fontSize: fontSize, accessibilityLabel: accessibilityLabel)
    }
}

/// Narrow SwiftUI bridge around the reusable `TerminalVtView` + `TerminalVtGrid`.
/// Owns a single `TerminalVtGrid` instance per representable coordinator and
/// resets its display when `follower.generation` advances.
private struct TaskTerminalGrid: NSViewRepresentable {
    let follower: TaskLogByteFollower
    let search: TaskTerminalSearchController
    let theme: TerminalTheme
    let fontFamily: String
    let fontSize: CGFloat
    let accessibilityLabel: String

    func makeCoordinator() -> Coordinator {
        Coordinator(theme: theme)
    }

    func makeNSView(context: Context) -> TerminalVtView {
        let view = TerminalVtView(
            theme: theme,
            fontFamily: fontFamily,
            fontSize: fontSize,
            grid: context.coordinator.grid
        )
        view.setAccessibilityDescription(accessibilityLabel)
        view.onSearchStateChanged = { [weak search] next in
            search?.syncState(next)
        }
        view.onFindRequested = { [weak search] in
            search?.open()
        }
        search.view = view
        context.coordinator.view = view
        let coordinator = context.coordinator
        coordinator.onDetach = { [follower] in follower.detachConsumer() }
        follower.attachConsumer { [weak coordinator] bytes, generation in
            coordinator?.receive(bytes, generation: generation)
        }
        return view
    }

    func updateNSView(_ view: TerminalVtView, context: Context) {
        view.update(theme: theme, fontFamily: fontFamily, fontSize: fontSize)
        view.setAccessibilityDescription(accessibilityLabel)
        search.view = view
        context.coordinator.sync(generation: follower.generation)
    }

    static func dismantleNSView(_ view: TerminalVtView, coordinator: Coordinator) {
        coordinator.detach()
        coordinator.view = nil
    }

    @MainActor final class Coordinator {
        let grid: TerminalVtGrid?
        weak var view: TerminalVtView?
        private var currentGeneration: UInt64 = 0
        private var buffered: [UInt8] = []
        var onDetach: (() -> Void)?

        init(theme: TerminalTheme) {
            self.grid = try? TerminalVtGrid(
                columns: 80,
                lines: 24,
                palette: theme.palette
            )
        }

        func detach() {
            onDetach?()
            onDetach = nil
        }

        func sync(generation: UInt64) {
            guard generation != currentGeneration else { return }
            currentGeneration = generation
            buffered.removeAll(keepingCapacity: true)
            view?.resetContent()
        }

        func receive(_ bytes: [UInt8], generation: UInt64) {
            if generation != currentGeneration {
                currentGeneration = generation
                buffered.removeAll(keepingCapacity: true)
                view?.resetContent()
            }
            if let view {
                if !buffered.isEmpty {
                    let pending = buffered
                    buffered.removeAll(keepingCapacity: true)
                    view.appendDisplayBytes(pending)
                }
                view.appendDisplayBytes(bytes)
            } else {
                buffered.append(contentsOf: bytes)
            }
        }
    }
}
