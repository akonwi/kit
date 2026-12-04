import AppKit
import ImageIO
import Observation
import UniformTypeIdentifiers

struct BrowserScreenshot: Sendable {
    let png: Data
    let image: CGImage
    let filename: String

    /// Keep WebKit's backing pixels when possible. These are the server's
    /// image attachment limits; local exports and attachments use the same PNG.
    static func encode(_ source: CGImage, date: Date) throws -> Self {
        var image = source
        let scale = min(1, 8192 / Double(max(source.width, source.height)),
                        sqrt(12_000_000 / (Double(source.width) * Double(source.height))))
        var factor = scale
        while true {
            try Task.checkCancellation()
            let width = max(1, Int(Double(source.width) * factor))
            let height = max(1, Int(Double(source.height) * factor))
            if width != image.width || height != image.height {
                guard let resized = BrowserAgentPlugin.resize(source, width: width, height: height) else {
                    throw BrowserAgentError("Couldn’t resize the screenshot.")
                }
                image = resized
            }
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil) else {
                throw BrowserAgentError("Couldn’t encode the screenshot.")
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw BrowserAgentError("Couldn’t encode the screenshot.") }
            if bytes.length <= 10 * 1024 * 1024 {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
                return Self(png: bytes as Data, image: image, filename: "Screenshot \(formatter.string(from: date)).png")
            }
            factor *= 0.8
        }
    }

    func save(in folder: URL = BrowserDownloads.folder) throws -> URL {
        while true {
            try Task.checkCancellation()
            let file = BrowserDownloads.destination(for: filename, in: folder)
            do {
                try png.write(to: file, options: [.withoutOverwriting])
                return file
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                // A different download reserved that name after destination().
                continue
            }
        }
    }
}

@MainActor @Observable
final class BrowserScreenshotSession {
    enum CaptureState: Equatable {
        case picking, capturing, failed(String), finished

        var instruction: String {
            switch self {
            case .picking, .finished: "Click element · Drag region"
            case .capturing: "Capturing…"
            case .failed(let message): message
            }
        }
    }

    enum Feedback: Equatable {
        case none, saving, saved, added, failed(String)

        var text: String? {
            switch self {
            case .none: nil
            case .saving: "Saving…"
            case .saved: "Saved to Downloads"
            case .added: "Added to message"
            case .failed(let reason): reason
            }
        }
    }

    let picker: BrowserAnnotationSession
    private(set) var state = CaptureState.picking
    private(set) var screenshot: BrowserScreenshot?
    private(set) var feedback = Feedback.none
    private(set) var savedFile: URL?
    private(set) var added = false
    var dragRect: CGRect?
    private let engine: any BrowserEngine
    private var ended = false
    private var encoding: Task<BrowserScreenshot, Error>?

    init(engine: any BrowserEngine) {
        self.engine = engine
        picker = BrowserAnnotationSession(engine: engine)
    }

    func end() {
        if !ended { picker.end() }
        ended = true
        encoding?.cancel()
    }

    static func region(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(end.x - start.x), height: abs(end.y - start.y))
    }

    static func captureRect(_ rect: CGRect, viewport: CGSize) -> CGRect? {
        guard [rect.minX, rect.minY, rect.width, rect.height, viewport.width, viewport.height].allSatisfy(\.isFinite) else { return nil }
        let bounds = CGRect(origin: .zero, size: viewport)
        let area = rect.intersection(bounds)
        guard !area.isNull, area.width >= 1, area.height >= 1 else { return nil }
        return area.integral.intersection(bounds)
    }

    enum Target { case viewport, region(CGRect), element(CGPoint, deep: Bool) }

    func capture(_ target: Target) async {
        guard !ended, state != .capturing, state != .finished else { return }
        state = .capturing
        dragRect = nil
        do {
            let size = engine.view.bounds.size
            let rect: CGRect
            switch target {
            case .viewport: rect = CGRect(origin: .zero, size: size)
            case .region(let region): rect = region
            case .element(let point, let deep):
                let selected = await picker.target(at: point, deep: deep)
                guard !ended else { return }
                guard let selected else {
                    state = .failed("Couldn’t select an element. Try again.")
                    return
                }
                rect = picker.viewRect(selected)
            }
            guard engine.view.bounds.size == size, let area = Self.captureRect(rect, viewport: size) else {
                state = .failed("Couldn’t capture that area. Try again.")
                return
            }
            let image = try await engine.pageImage(of: area)
            guard !ended else { return }
            let date = Date()
            let task = Task.detached { try BrowserScreenshot.encode(image, date: date) }
            encoding = task
            defer { encoding = nil }
            let result = try await task.value
            guard !ended else { return }
            screenshot = result
            state = .finished
            end()
        } catch {
            guard !ended else { return }
            state = .failed("Couldn’t capture the page. Try again.")
        }
    }

    func copy(write: (Data) -> Bool = { png in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setData(png, forType: .png)
    }) {
        guard let screenshot, feedback != .saving else { return }
        if !write(screenshot.png) {
            feedback = .failed("Couldn’t copy the screenshot.")
        } else if feedback == .failed("Couldn’t copy the screenshot.") {
            feedback = .none
        }
    }

    func save(write: @escaping @Sendable (BrowserScreenshot) throws -> URL = { try $0.save() }) async {
        guard let screenshot, feedback != .saving else { return }
        feedback = .saving
        do {
            savedFile = try await Task.detached { try write(screenshot) }.value
            feedback = .saved
        } catch {
            feedback = .failed("Couldn’t save to Downloads.")
        }
    }

    func add(to enqueue: (BrowserScreenshot) -> String?) {
        guard let screenshot, !added, feedback != .saving else { return }
        if let reason = enqueue(screenshot) {
            feedback = .failed(reason)
        } else {
            added = true
            feedback = .added
        }
    }
}
