import AppKit
import SwiftUI

struct BrowserScreenshotStrip: View {
    @Environment(\.mica) private var theme
    let session: BrowserScreenshotSession
    let capture: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if session.state == .capturing { KitSpinner() }
            Text(session.state.instruction)
                .foregroundStyle(messageColor)
                .lineLimit(1)
            Spacer(minLength: 0)
            if session.state != .capturing {
                Button("Visible Area ↵", action: capture)
                    .accessibilityLabel("Capture visible area")
                    .buttonStyle(SmallButtonStyle(bordered: true))
            }
            Button("Cancel", action: cancel).buttonStyle(SmallButtonStyle(bordered: true))
        }
        .font(.kit(size: 11.5))
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(theme.raised)
        .overlay(alignment: .bottom) { Rule() }
    }

    private var messageColor: Color {
        if case .failed = session.state { return theme.danger }
        return theme.muted
    }
}

struct BrowserScreenshotOverlay: View {
    @Environment(\.mica) private var theme
    let session: BrowserScreenshotSession
    let page: NSView
    let capture: (BrowserScreenshotSession.Target) -> Void
    let cancel: () -> Void

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                AnnotationPointerLayer(session: session.picker, page: page, focusRequest: 0,
                                       screenshot: session, capture: capture, escape: cancel)
                if session.state != .capturing {
                    if let drag = session.dragRect,
                       let rect = BrowserScreenshotSession.captureRect(drag, viewport: geometry.size) {
                        SelectionBox(color: theme.accent).frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY).allowsHitTesting(false)
                    } else if session.dragRect == nil, let hovered = session.picker.page.hovered,
                              let rect = BrowserScreenshotSession.captureRect(session.picker.viewRect(hovered), viewport: geometry.size) {
                        Rectangle().strokeBorder(theme.accent)
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY).allowsHitTesting(false)
                        Text(hovered.label).font(.kit(size: 10.5, weight: .medium, design: .monospaced))
                            .lineLimit(1).foregroundStyle(.white)
                            .padding(.horizontal, 4).frame(height: 15)
                            .background(theme.accent, in: RoundedRectangle(cornerRadius: 2))
                            .offset(x: rect.minX, y: rect.minY >= 17 ? rect.minY - 17 : rect.minY + 2)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .clipped()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { session.picker.viewSize = $0 }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: BrowserAnnotationSession.followInterval)
                guard !Task.isCancelled else { break }
                if session.state != .capturing, session.dragRect == nil { await session.picker.follow() }
            }
        }
    }
}

struct BrowserScreenshotPopover: View {
    @Environment(\.mica) private var theme
    let session: BrowserScreenshotSession
    let image: BrowserScreenshot
    let attach: (BrowserScreenshot) -> String?
    let attachDisabled: Bool
    let canCapture: Bool
    let newScreenshot: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Screenshot").fontWeight(.semibold)
            Image(decorative: image.image, scale: 1).resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 144)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .accessibilityLabel("Screenshot preview")
            HStack(spacing: 8) {
                Button("Copy") { session.copy() }
                Button("Save") { Task { await session.save() } }
                    .help("Save to Downloads")
                Button("Add to message") { session.add(to: attach) }
                    .disabled(attachDisabled || session.added)
            }
            .buttonStyle(SmallButtonStyle(bordered: true))
            .disabled(session.feedback == .saving)
            if let feedback = session.feedback.text {
                HStack(spacing: 6) {
                    Text(feedback).foregroundStyle(feedbackColor)
                    if let saved = session.savedFile, session.feedback == .saved {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                            .buttonStyle(SmallButtonStyle())
                    }
                }
            }
            Rule()
            Button("New Screenshot", action: newScreenshot)
                .buttonStyle(SmallButtonStyle())
                .disabled(!canCapture || session.feedback == .saving)
        }
        .padding(12)
        .frame(width: 264, alignment: .leading)
        .font(.kit(size: 12))
        .foregroundStyle(theme.text)
        .background(theme.surface)
        .onChange(of: session.feedback) {
            if let text = session.feedback.text { AccessibilityAnnouncement.post(text) }
        }
    }

    private var feedbackColor: Color {
        if case .failed = session.feedback { return theme.danger }
        return theme.muted
    }
}
