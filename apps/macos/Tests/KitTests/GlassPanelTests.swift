import KitConversationUI
import SwiftUI
import Testing
@testable import Kit

/// Glass surfaces (ADR 0105): a panel is glass only while it floats and the
/// window's own frame could be, and controls on it are filled with some of
/// the theme's text colour.
struct GlassPanelTests {
    @Test(arguments: [
        (floating: true, enabled: true, reduce: false, contrast: false, available: true, backing: PanelBacking.glass),
        (floating: false, enabled: true, reduce: false, contrast: false, available: true, backing: .solid),
        (floating: true, enabled: false, reduce: false, contrast: false, available: true, backing: .solid),
        (floating: true, enabled: true, reduce: true, contrast: false, available: true, backing: .solid),
        (floating: true, enabled: true, reduce: false, contrast: false, available: false, backing: .solid),
        (floating: true, enabled: true, reduce: false, contrast: true, available: true, backing: .contrast),
        (floating: false, enabled: false, reduce: false, contrast: true, available: false, backing: .contrast),
    ])
    func aPanelIsGlassOnlyWhileItFloatsAndGlassIsOn(floating: Bool, enabled: Bool, reduce: Bool, contrast: Bool,
                                                    available: Bool, backing: PanelBacking) {
        #expect(PanelBacking.choose(floating: floating, enabled: enabled, reduceTransparency: reduce,
                                    increaseContrast: contrast, available: available) == backing)
    }

    @Test(arguments: [
        (fill: InkFill.hover, light: 0.04, dark: 0.04),
        (fill: .press, light: 0.08, dark: 0.12),
        (fill: .selection, light: 0.12, dark: 0.18),
        (fill: .secondary, light: 0.08, dark: 0.12),
        (fill: .secondaryHover, light: 0.12, dark: 0.18),
        (fill: .secondaryPress, light: 0.16, dark: 0.24),
    ])
    func controlsAreFilledWithTheTextColour(fill: InkFill, light: Double, dark: Double) {
        #expect(fill.opacity(dark: false) == light)
        #expect(fill.opacity(dark: true) == dark)
    }
}
