import AppKit
import SwiftUI

/// Narrow SwiftUI bridge around the reusable `TerminalVtView` + `TerminalVtGrid`.
/// Owns a single `TerminalVtGrid` instance per representable coordinator and
/// resets its display when `follower.generation` advances.
struct TaskTerminalView: NSViewRepresentable {
    let follower: TaskLogByteFollower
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
