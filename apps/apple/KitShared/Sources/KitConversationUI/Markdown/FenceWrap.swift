import SwiftUI

/// The Wrap choices made on fenced cards, by the view that shows them, so
/// a card rebuilt as its row scrolls back keeps the reader's choice. A card
/// that has none follows its default. Choices last as long as this state:
/// a session's transcript keeps them until the session closes, a Markdown
/// preview until it closes, and neither saves them.
@MainActor @Observable public final class FenceWrapState {
    /// The choices in each scope, such as a transcript message, by card.
    private var choices: [String: [FenceWrapCard: Bool]] = [:]

    public init() {}

    /// Whether the card in `scope` wraps: the reader's choice, or `fallback`.
    public func wraps(_ card: FenceWrapCard, in scope: String, default fallback: Bool) -> Bool {
        choices[scope]?[card] ?? fallback
    }

    /// Records the reader's choice for the card in `scope`.
    public func set(_ wraps: Bool, for card: FenceWrapCard, in scope: String) {
        choices[scope, default: [:]][card] = wraps
    }

    /// Forgets the choices in scopes no longer shown.
    public func retain(scopes: Set<String>) {
        choices = choices.filter { scopes.contains($0.key) }
    }
}

/// A fenced card, known by where it sits in its scope's Markdown and what
/// it shows, so two identical fences keep their own choices and a card
/// whose source changes starts again from its default.
public struct FenceWrapCard: Hashable {
    /// The card's place in its scope's Markdown; see `fenceWrapPosition`.
    let position: String
    let language: String
    let source: String

    public init(position: String, language: String, source: String) {
        self.position = position
        self.language = language
        self.source = source
    }

    /// Whether the card wraps until the reader chooses. Code drawn with
    /// box-drawing characters, as a tree or an ASCII diagram is, doesn't:
    /// wrapping would break its columns.
    public var wrapsByDefault: Bool {
        !source.unicodeScalars.contains { (0x2500...0x257F).contains($0.value) }
    }
}

/// Where a fenced card keeps its Wrap choice: the state, and the scope in it.
public struct FenceWrapScope: Sendable {
    let state: FenceWrapState
    let id: String

    public init(state: FenceWrapState, id: String) {
        self.state = state
        self.id = id
    }
}

extension EnvironmentValues {
    /// Where fenced cards keep their Wrap choice; without one, a card keeps
    /// it only as long as the card's view lasts.
    @Entry public var fenceWrap: FenceWrapScope? = nil

    /// The place of the Markdown block being drawn, as the indices of the
    /// blocks and list items holding it, such as `/2/1.0/0`.
    @Entry public var fenceWrapPosition = ""
}

/// A fenced card's Wrap choice, kept in the environment's scope when there
/// is one and in the card's own state otherwise.
public struct FenceWrapChoice: DynamicProperty {
    @Environment(\.fenceWrap) private var scope
    @State private var local: Bool?

    public init() {}

    /// Whether `card` wraps: the reader's choice, or its default.
    @MainActor private func wraps(_ card: FenceWrapCard) -> Bool {
        if let scope { return scope.state.wraps(card, in: scope.id, default: card.wrapsByDefault) }
        return local ?? card.wrapsByDefault
    }

    /// The choice as a binding for the card's Wrap button.
    @MainActor public func binding(_ card: FenceWrapCard) -> Binding<Bool> {
        Binding {
            wraps(card)
        } set: { wraps in
            if let scope { scope.state.set(wraps, for: card, in: scope.id) } else { local = wraps }
        }
    }
}
