import AppKit
import Observation
import SwiftUI

/// Observable bridge for the find bar in `TaskLogPane`, backed by
/// `libghostty-vt`'s native full-scrollback `GhosttySearch`.
@MainActor @Observable
final class TaskTerminalSearchController {
    var isPresented = false
    var query = ""
    private(set) var focusRequest: UInt64 = 0
    private(set) var state = VtSearchState.empty
    @ObservationIgnored weak var view: TerminalVtView?

    func open() {
        isPresented = true
        focusRequest &+= 1
        if !query.isEmpty {
            state = view?.search(for: query) ?? .empty
        }
    }

    func close() {
        isPresented = false
        query = ""
        state = .empty
        view?.clearSearch()
    }

    func updateQuery(_ value: String) {
        query = value
        state = view?.search(for: value) ?? .empty
    }

    func next() {
        guard !query.isEmpty else { return }
        state = view?.searchNext() ?? .empty
    }

    func previous() {
        guard !query.isEmpty else { return }
        state = view?.searchPrevious() ?? .empty
    }

    func useSelection() {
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

    var countLabel: String {
        guard !query.isEmpty else { return "" }
        guard state.total > 0 else { return "No matches" }
        let current = (state.selectedIndex ?? 0) + 1
        return "\(current) of \(state.total)"
    }
}

/// Narrow SwiftUI bridge around the reusable `TerminalVtView` + `TerminalVtGrid`.
/// Owns a single `TerminalVtGrid` instance per representable coordinator and
/// resets its display when `follower.generation` advances.
struct TaskTerminalView: NSViewRepresentable {
    let follower: TaskLogByteFollower
    let search: TaskTerminalSearchController
    let theme: MicaTheme
    let accessibilityLabel: String

    func makeCoordinator() -> Coordinator {
        Coordinator(theme: theme)
    }

    func makeNSView(context: Context) -> TerminalVtView {
        let typography = Typography.shared
        let view = TerminalVtView(
            theme: theme,
            fontFamily: typography.monoFamily,
            fontSize: typography.monoSize,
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
        let typography = Typography.shared
        view.update(theme: theme, fontFamily: typography.monoFamily, fontSize: typography.monoSize)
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

        init(theme: MicaTheme) {
            self.grid = try? TerminalVtGrid(
                columns: 80,
                lines: 24,
                palette: TerminalVtView.palette(from: theme)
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
