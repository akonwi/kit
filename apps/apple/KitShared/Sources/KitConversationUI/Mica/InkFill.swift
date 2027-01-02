import SwiftUI

/// The Mac's fills behind controls: some of the theme's text colour, so
/// whatever is under the control, glass or solid, keeps its own colour.
public enum InkFill: CaseIterable, Sendable {
    /// A row, tab or plain control under the pointer.
    case hover
    /// A plain control while it's pressed.
    case press
    /// The current row, tab or menu item.
    case selection
    case secondary, secondaryHover, secondaryPress

    public func opacity(dark: Bool) -> Double {
        switch self {
        case .hover: 0.04
        case .press, .secondary: dark ? 0.12 : 0.08
        case .selection, .secondaryHover: dark ? 0.18 : 0.12
        case .secondaryPress: dark ? 0.24 : 0.16
        }
    }
}
