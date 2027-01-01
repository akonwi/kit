import KitConversationUI
import SwiftUI

extension Theme {
    /// The fill of a code, figure or diagram card, as one opaque color.
    static let card = ConversationTheme.card(surface: surface, text: text)

    /// The theme shared conversation views draw with: Kit's palette and the
    /// system font.
    static let conversation = ConversationTheme(
        surface: surface, raised: raised, hover: hover, border: border, strongBorder: strongBorder,
        text: text, muted: muted, accent: accent, success: success, warning: warning, danger: danger,
        font: { size, weight, design in .system(size: size, weight: weight, design: design) })
}
