import KitClient
import KitPresentation
import Synchronization
import SwiftUI
import Testing
import UIKit
@testable import Kit

/// Task "dev" of session "s", whose log is `log` while `grown` is false and
/// `grownLog` after; the log is settled once it has grown, or at once when
/// nothing grows.
private final class LogServer: BackgroundTaskClient {
    let serverID = "task-layout-test"
    let isDemo = false
    let grown = Mutex(false)
    private let log: String
    private let grownLog: String?

    init(log: String, grownLog: String? = nil) {
        self.log = log
        self.grownLog = grownLog
    }

    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
    func backgroundTasks(session: String, running: Bool, limit: Int) async throws -> [BackgroundTaskRecord] { [] }
    func backgroundTaskPage(session: String, listing: BackgroundTaskListing, limit: Int,
                            cursor: String?) async throws -> BackgroundTaskPage {
        BackgroundTaskPage(tasks: [], nextCursor: nil)
    }
    func cancelBackgroundTask(session: String, id: String) async throws -> BackgroundTaskRecord {
        throw ClientError.http(409)
    }
    func readBackgroundTaskLog(session: String, id: String, offset: Int64) async throws -> BackgroundTaskLogChunk {
        let isGrown = grown.withLock { $0 }
        let text = isGrown ? grownLog ?? log : log
        let data = Data(text.utf8)
        let rest = data.count > offset ? data.subdata(in: Int(offset)..<data.count) : Data()
        return BackgroundTaskLogChunk(data: rest, offset: offset, nextOffset: Int64(data.count),
                                      size: Int64(data.count), settled: grownLog == nil || isGrown)
    }
}

/// Where a task's log screen shows its output: a log shorter than the
/// screen starts at its top; a longer one opens on its end and stays there
/// as it grows.
@MainActor @Suite(.serialized) struct TaskLogLayoutTests {
    private static let size = CGSize(width: 393, height: 400)
    /// The log's 16 pt padding.
    private static let padding: CGFloat = 16

    private static func lines(_ count: Int) -> String {
        (1...count).map { "line \($0)\n" }.joined()
    }

    /// The log screen of task "dev", reading from `server`, in a light window
    /// in the host app's scene, so SwiftUI keeps updating it.
    private func show(_ server: LogServer) throws -> UIWindow {
        let task = BackgroundTaskRecord(id: "task_1", sessionID: "s", key: "dev", command: "make dev", status: "running",
                                        exitCode: nil, signal: nil, cancelledBy: nil,
                                        startedAt: "2026-11-01T12:00:00Z", completedAt: nil)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: Self.size)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = UIHostingController(rootView: TaskLogScreen(
            id: task.id, session: "s", client: server, tasks: [task], stopping: [], stop: { _ in }))
        window.makeKeyAndVisible()
        return window
    }

    /// Where the window's safe area leaves the log's top and bottom.
    private func viewport(_ window: UIWindow) -> (top: CGFloat, bottom: CGFloat) {
        (window.safeAreaInsets.top + Self.padding, Self.size.height - window.safeAreaInsets.bottom - Self.padding)
    }

    /// The vertical extents, in points from the window's top, of the output
    /// drawn: rows whose left half differs from the surface, which shows
    /// three quarters of the way across.
    private func ink(_ window: UIWindow) -> (top: CGFloat, bottom: CGFloat)? {
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { context in
            window.layer.render(in: context.cgContext)
        }
        guard let cg = image.cgImage else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        func inked(_ y: Int) -> Bool {
            let surface = (y * width + width * 3 / 4) * 4
            return (0..<width / 2).contains { x in
                let pixel = (y * width + x) * 4
                return (0..<3).contains { abs(Int(pixels[pixel + $0]) - Int(pixels[surface + $0])) > 24 }
            }
        }
        let rows = (0..<height).filter(inked)
        guard let first = rows.first, let last = rows.last else { return nil }
        return (CGFloat(first) / 2, CGFloat(last + 1) / 2)
    }

    /// Waits until the screen draws `condition`, and returns where it drew.
    private func drawn(_ window: UIWindow, _ condition: ((top: CGFloat, bottom: CGFloat)) -> Bool) async throws
        -> (top: CGFloat, bottom: CGFloat) {
        let deadline = ContinuousClock.now + .seconds(30)
        var last: (top: CGFloat, bottom: CGFloat)?
        while ContinuousClock.now < deadline {
            last = ink(window)
            if let last, condition(last) { return last }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("The screen never drew what was expected; it drew \(String(describing: last))")
        return try #require(last)
    }

    @Test func aShortLogStartsAtTheTopOfTheScreen() async throws {
        let window = try show(LogServer(log: Self.lines(3)))
        defer { window.isHidden = true }
        let view = viewport(window)
        // Three 11 pt lines, from the top of the log.
        let ink = try await drawn(window) { $0.bottom - $0.top > 26 }
        #expect(ink.top >= view.top && ink.top <= view.top + 6, "output from \(ink.top), log from \(view.top)")
        #expect(ink.bottom <= view.top + 3 * 15, "output to \(ink.bottom)")
    }

    @Test func aLongLogOpensOnItsEnd() async throws {
        let window = try show(LogServer(log: Self.lines(100)))
        defer { window.isHidden = true }
        let view = viewport(window)
        let ink = try await drawn(window) { $0.bottom > view.bottom - 15 }
        #expect(ink.bottom <= view.bottom, "output to \(ink.bottom), log to \(view.bottom)")
    }

    @Test func aShortLogThatGrowsPastTheScreenFollowsItsEnd() async throws {
        let server = LogServer(log: Self.lines(2), grownLog: Self.lines(100))
        let window = try show(server)
        defer { window.isHidden = true }
        let view = viewport(window)
        let short = try await drawn(window) { $0.bottom - $0.top > 12 }
        #expect(short.top >= view.top && short.top <= view.top + 6, "output from \(short.top), log from \(view.top)")
        server.grown.withLock { $0 = true }
        let grown = try await drawn(window) { $0.bottom > view.bottom - 15 }
        #expect(grown.bottom <= view.bottom, "output to \(grown.bottom), log to \(view.bottom)")
    }
}
