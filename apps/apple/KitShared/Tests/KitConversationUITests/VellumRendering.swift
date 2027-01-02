import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import KitConversationUI

// Offscreen renders of shared views over a board's backdrop, attached to the
// test run for comparing with Vellum. See the package README for board refs.

#if os(macOS)
private let scale: CGFloat = 2
#else
private let scale: CGFloat = 3
#endif

@discardableResult
@MainActor func render(_ view: some View, name: String, width: CGFloat?, theme: ConversationTheme,
                    typeSize: DynamicTypeSize = .large) throws -> CGImage {
    let dark = theme.dark == true
    #if os(macOS)
    // The glass behind the controls resolves to a lighter neutral in dark mode.
    let backdrop = dark ? Color(.sRGB, white: 42.0 / 255) : theme.surface
    #else
    let backdrop = theme.surface
    #endif
    let renderer = ImageRenderer(content: view.foregroundStyle(theme.text).background(backdrop)
        .environment(\.conversationTheme, theme)
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.dynamicTypeSize, typeSize)
        .environment(\.displayScale, scale))
    renderer.scale = scale
    renderer.proposedSize = ProposedViewSize(width: width, height: nil)
    let image = try #require(renderer.cgImage)
    try attach(image, name: "\(name)-\(dark ? "dark" : "light").png")
    return image
}

func fixtureTheme(dark: Bool) -> ConversationTheme {
    func neutral(_ light: Double, _ night: Double) -> Color {
        Color(.sRGB, white: (dark ? night : light) / 255)
    }
    var theme = ConversationTheme.system
    theme.surface = neutral(255, 9)
    theme.text = neutral(18, 242)
    theme.muted = neutral(82, 161)
    theme.hover = neutral(239, 22)
    theme.border = neutral(219, 46)
    theme.accent = dark ? Color(.sRGB, red: 85/255, green: 150/255, blue: 1)
                        : Color(.sRGB, red: 41/255, green: 101/255, blue: 233/255)
    theme.warning = dark ? Color(.sRGB, red: 1, green: 154/255, blue: 89/255)
                         : Color(.sRGB, red: 181/255, green: 74/255, blue: 0)
    theme.dark = dark
    return theme
}

/// The theme the Markdown boards are drawn in.
func markdownTheme(dark: Bool) -> ConversationTheme {
    var theme = fixtureTheme(dark: dark)
    func color(_ red: Double, _ green: Double, _ blue: Double) -> Color {
        Color(.sRGB, red: red / 255, green: green / 255, blue: blue / 255)
    }
    theme.success = dark ? color(101, 218, 132) : color(0, 105, 21)
    theme.warning = dark ? color(255, 154, 89) : color(141, 32, 0)
    theme.danger = dark ? color(255, 144, 136) : color(152, 24, 31)
    theme.strongBorder = Color(.sRGB, white: (dark ? 92 : 161) / 255)
    return theme
}

func attach(_ image: CGImage, name: String) throws {
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    Attachment.record(data as Data, named: name)
}
