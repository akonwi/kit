import SwiftUI

/// The Wrap choices made on fenced cards, by the view that shows them, so
/// a card rebuilt as its row scrolls back keeps the reader's choice. A card
/// that has none follows its default. Choices last as long as this state:
/// a session's transcript keeps them until the session closes, a Markdown
/// preview until it closes, and neither saves them.
@MainActor @Observable final class FenceWrapState {
    /// The choices in each scope, such as a transcript message, by card.
    private var choices: [String: [FenceWrapCard: Bool]] = [:]

    /// Whether the card in `scope` wraps: the reader's choice, or `fallback`.
    func wraps(_ card: FenceWrapCard, in scope: String, default fallback: Bool) -> Bool {
        choices[scope]?[card] ?? fallback
    }

    /// Records the reader's choice for the card in `scope`.
    func set(_ wraps: Bool, for card: FenceWrapCard, in scope: String) {
        choices[scope, default: [:]][card] = wraps
    }

    /// Forgets the choices in scopes no longer shown.
    func retain(scopes: Set<String>) {
        choices = choices.filter { scopes.contains($0.key) }
    }
}

/// A fenced card, known by where it sits in its scope's Markdown and what
/// it shows, so two identical fences keep their own choices and a card
/// whose source changes starts again from its default.
struct FenceWrapCard: Hashable {
    /// The card's place in its scope's Markdown; see `fenceWrapPosition`.
    let position: String
    let language: String
    let source: String
}

/// Where a fenced card keeps its Wrap choice: the state, and the scope in it.
struct FenceWrapScope {
    let state: FenceWrapState
    let id: String
}

private struct FenceWrapScopeKey: EnvironmentKey {
    static let defaultValue: FenceWrapScope? = nil
}

private struct FenceWrapPositionKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    /// Where fenced cards keep their Wrap choice; without one, a card keeps
    /// it only as long as the card's view lasts.
    var fenceWrap: FenceWrapScope? {
        get { self[FenceWrapScopeKey.self] }
        set { self[FenceWrapScopeKey.self] = newValue }
    }

    /// The place of the Markdown block being drawn, as the indices of the
    /// blocks and list items holding it, such as `/2/1.0/0`.
    var fenceWrapPosition: String {
        get { self[FenceWrapPositionKey.self] }
        set { self[FenceWrapPositionKey.self] = newValue }
    }
}

/// A fenced card's Wrap choice, kept in the environment's scope when there
/// is one and in the card's own state otherwise.
struct FenceWrapChoice: DynamicProperty {
    @Environment(\.fenceWrap) private var scope
    @State private var local: Bool?

    /// Whether `card` wraps, with `fallback` until the reader chooses.
    @MainActor func wraps(_ card: FenceWrapCard, default fallback: Bool) -> Bool {
        if let scope { return scope.state.wraps(card, in: scope.id, default: fallback) }
        return local ?? fallback
    }

    /// The choice as a binding for the card's Wrap button.
    @MainActor func binding(_ card: FenceWrapCard, default fallback: Bool) -> Binding<Bool> {
        Binding {
            wraps(card, default: fallback)
        } set: { wraps in
            if let scope { scope.state.set(wraps, for: card, in: scope.id) } else { local = wraps }
        }
    }
}
