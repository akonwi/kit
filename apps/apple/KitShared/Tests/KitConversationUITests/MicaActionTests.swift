import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import KitConversationUI

/// Kit/apple/flows/interactions. See the package README for board refs.
@MainActor
struct MicaActionTests {
    #if os(macOS)
    private let scale: CGFloat = 2
    #else
    private let scale: CGFloat = 3
    #endif

    @Test(arguments: [false, true])
    func sessionMarks(dark: Bool) throws {
        var theme = fixtureTheme(dark: dark)
        theme.strongBorder = Color(.sRGB, white: (dark ? 88.0 : 171.0) / 255)
        let frame = Color(.sRGB, white: (dark ? 15.0 : 246.0) / 255)
        #if os(macOS)
        let kinds: [MicaSessionMark.Kind] = [.idle, .waiting, .working]
        #else
        let kinds: [MicaSessionMark.Kind] = [.idle, .waiting, .working, .stale]
        #endif
        for kind in kinds {
            let lane = MicaSessionMark(kind).background(frame)
            let image = try render(lane, name: "session-\(kind.rawValue)", width: nil, theme: theme)
            #if os(macOS)
            #expect(image.width == 36 && image.height == 36)
            #else
            #expect(image.width == 60 && image.height == 66)
            #endif
        }
    }

    @Test(arguments: [false, true])
    func guidedDots(dark: Bool) throws {
        let image = try render(MicaPageDots(page: 1, count: 3), name: "dots", width: nil, theme: fixtureTheme(dark: dark))
        #if os(macOS)
        #expect(image.width == 56 && image.height == 12)
        #else
        #expect(image.width == 99 && image.height == 21)
        #endif
    }

    @Test(arguments: [false, true])
    func waitingMark(dark: Bool) throws {
        let theme = fixtureTheme(dark: dark)
        let dot = MicaWaitingDot().background(theme.surface)
        let image = try render(dot, name: "waiting", width: nil, theme: theme)
        #if os(macOS)
        #expect(image.width == 14 && image.height == 14)
        #else
        #expect(image.width == 24 && image.height == 24)
        #endif
    }

    #if os(iOS)
    @Test(arguments: [false, true])
    func foldedRequest(dark: Bool) throws {
        // ImageRenderer leaves native glass blank. Render the row inside it.
        let row = PendingRequestRow(title: "Where should I push this?") {}
        let image = try render(row, name: "folded", width: 370, theme: fixtureTheme(dark: dark))
        #expect(image.width == 1110 && image.height == 168)
    }

    @Test func guidedAnswersWaitForTheSingleAction() {
        let flow = InteractionFlow(title: "Release notes", questions: [
            .init(prompt: "What changed?", kind: .text),
            .init(prompt: "Platforms?", kind: .multiselect, required: false, options: ["Mac", "iPhone"]),
            .init(prompt: "Publish?", kind: .boolean, options: ["true", "false"])
        ])
        flow.answers[0].text = "  "
        #expect(flow.phoneAction == nil)
        #expect(!flow.advancePhoneQuestion())
        #expect(flow.step == 0)
        flow.answers[0].text = " Updated "
        #expect(flow.phoneAction == "Next")
        #expect(!flow.advancePhoneQuestion())
        #expect(flow.phoneAction == "Skip")
        flow.selectPhoneAnswer(1)
        #expect(flow.step == 1)
        #expect(flow.phoneAction == "Next")
        #expect(!flow.advancePhoneQuestion())
        flow.selectPhoneAnswer(1)
        #expect(flow.phoneAction == "Submit")
        flow.back()
        #expect(flow.answers[1].choices == ["iPhone"])
        flow.selectPhoneAnswer(1)
        #expect(flow.phoneAction == "Skip")
        #expect(!flow.advancePhoneQuestion())
        #expect(flow.answers[1].skipped)
        #expect(flow.answers[0].text == "Updated")
        #expect(flow.answers[2].choices == ["false"])
        #expect(flow.advancePhoneQuestion())
        flow.submitting = true
        flow.selectPhoneAnswer(0)
        #expect(flow.answers[2].choices == ["false"])
        #expect(!flow.advancePhoneQuestion())
    }

    @Test func optionalRadioDoesNotSubmitTheCursor() {
        let flow = InteractionFlow(title: "Destination", guided: true, questions: [
            .init(prompt: "Branch?", kind: .select, required: false, options: ["main", "topic"])
        ])
        #expect(flow.phoneAction == "Skip")
        flow.selectPhoneAnswer(0)
        #expect(flow.phoneAction == "Submit")
        flow.selectPhoneAnswer(0)
        #expect(flow.advancePhoneQuestion())
        #expect(flow.answers[0].skipped)
    }
    #endif

    @Test func progressFollowsTheSubmittedAnswer() {
        let flow = InteractionFlow(title: "Run git push?", questions: [.init(prompt: "", kind: .boolean)])
        #expect(flow.confirm(false))
        flow.submitting = true
        #expect(flow.submittingConfirmation(false))
        #expect(!flow.submittingConfirmation(true))
        flow.submitting = false
        #expect(!flow.submittingConfirmation(false))
    }

    @Test(arguments: [false, true])
    func approvalActions(dark: Bool) throws {
        let theme = fixtureTheme(dark: dark)
        for primary in [false, true] {
            let button = DockButton(title: primary ? "Allow" : "Deny", primary: primary, key: primary ? "y" : "n") {}
            #if os(macOS)
            let width: CGFloat? = nil
            #else
            let width: CGFloat? = 176
            #endif
            let image = try render(button, name: primary ? "allow" : "deny", width: width, theme: theme)
            #if os(macOS)
            #expect(image.height == 64)
            #expect(image.width == (primary ? 138 : 134))
            #else
            #expect(image.height == 144)
            #expect(image.width == 528)
            #endif
        }
    }

    @Test(arguments: [false, true])
    func singleChoice(dark: Bool) throws {
        let theme = fixtureTheme(dark: dark)
        let flow = InteractionFlow(title: "Where should I push this?", questions: [
            .init(prompt: "", kind: .select, options: ["a", "b", "c"],
                  optionLabels: ["a": "Push to main", "b": "Update PR #412", "c": "Don’t push yet"],
                  optionDetails: ["a": "Fast-forward main. The PR closes as merged.",
                                  "b": "Keeps the review open for another look."])
        ])
        flow.cursor = 1
        #if os(macOS)
        // ImageRenderer measures a ScrollView but leaves its contents blank.
        let rows = DockOptionList(flow: flow) { _ in }.rows
        let image = try render(rows, name: "options", width: 484, theme: theme)
        #expect(image.width == 968)
        #expect(image.height == 272)
        // The second row has a 6% wash, even in an offscreen render.
        let first = try gray(image, x: 940, y: 50)
        let second = try gray(image, x: 940, y: 154)
        #expect((10...18).contains(dark ? second - first : first - second))
        #else
        let rows = OptionList(flow: flow, enabled: true) { _ in }
        let image = try render(rows, name: "options", width: 362, theme: theme)
        #expect(image.width == 1086)
        #expect(image.height == 519)
        let large = try render(rows, name: "options-large", width: 280, theme: theme, typeSize: .accessibility3)
        #expect(large.width == 840)
        #expect(large.height > image.height)
        #endif
    }

    @Test(arguments: [false, true])
    func multipleChoice(dark: Bool) throws {
        let flow = InteractionFlow(title: "Platforms", questions: [
            .init(prompt: "", kind: .multiselect, options: ["Mac app", "iPhone app", "Terminal (kit)"])
        ])
        _ = flow.choose(0)
        _ = flow.choose(1)
        #if os(macOS)
        let rows = DockOptionList(flow: flow) { _ in }.rows
        let image = try render(rows, name: "multiple", width: 484, theme: fixtureTheme(dark: dark))
        #expect(image.width == 968)
        #expect(image.height == 200)
        #else
        let rows = OptionList(flow: flow, enabled: true) { _ in }
        let image = try render(rows, name: "multiple", width: 362, theme: fixtureTheme(dark: dark))
        #expect(image.width == 1086)
        #expect(image.height == 417)
        #endif
    }

    @Test(arguments: [false, true])
    func headerAction(dark: Bool) throws {
        let theme = fixtureTheme(dark: dark)
        #if os(macOS)
        let button = Button {} label: { ConversationIconView(.x, size: 12) }.buttonStyle(MicaIconButtonStyle())
        let image = try render(button, name: "close", width: nil, theme: theme)
        #expect(image.width == 48 && image.height == 48)
        #else
        let button = CollapseButton {}
        let target = try render(button, name: "target", width: nil, theme: theme)
        #expect(target.width == 132 && target.height == 132)
        let image = try render(button.padding(-8), name: "collapse", width: nil, theme: theme)
        #expect(image.width == 84 && image.height == 84)
        #endif
    }

    @Test(arguments: [false, true])
    func answerSurface(dark: Bool) throws {
        let theme = fixtureTheme(dark: dark)
        #if os(macOS)
        let label = Text("Paste the address your browser ended up at").font(theme.font(size: 14))
            .foregroundStyle(theme.muted).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
        let width: CGFloat = 484
        #else
        let label = Text("Receipts").font(.body).foregroundStyle(theme.text)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14)
        let width: CGFloat = 362
        #endif
        for focused in [false, true] {
            let image = try render(label.micaFieldSurface(focused: focused), name: focused ? "focused" : "field",
                                   width: width, theme: theme)
            #if os(macOS)
            #expect(image.width == 968 && image.height == 72)
            #else
            #expect(image.width == 1086 && image.height == 132)
            #endif
        }
    }

    #if os(macOS)
    private func gray(_ image: CGImage, x: Int, y: Int) throws -> Int {
        let pixel = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(try #require(context.data).load(as: UInt8.self))
    }
    #endif

    @discardableResult
    private func render(_ view: some View, name: String, width: CGFloat?, theme: ConversationTheme,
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

    private func fixtureTheme(dark: Bool) -> ConversationTheme {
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

    private func attach(_ image: CGImage, name: String) throws {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        Attachment.record(data as Data, named: name)
    }
}
