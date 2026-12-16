import AppKit
import Foundation
import KitClient
import KitPresentation
import Synchronization
import SwiftUI
import Testing
@testable import Kit

/// Session "s" running task "dev", whose log is `log` while `grown` is
/// false and `grownLog` after; the log is settled once it has grown, or at
/// once when nothing grows.
private actor LogServer: BackgroundTaskClient {
    nonisolated let serverID = "task-layout-test"
    nonisolated let isDemo = false
    nonisolated let grown = Mutex(false)
    private var receiver: (@Sendable (SessionExcerpt) async -> Void)?
    private let log: String
    private let grownLog: String?

    init(log: String, grownLog: String? = nil) {
        self.log = log
        self.grownLog = grownLog
    }

    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {
        receiver = receive
        while !Task.isCancelled { try await Task.sleep(for: .seconds(1)) }
    }
    func emit(_ snapshot: SessionExcerpt) async { await receiver?(snapshot) }
    func ready() -> Bool { receiver != nil }

    func backgroundTasks(session: String, running: Bool, limit: Int) async throws -> [BackgroundTaskRecord] { [] }
    func backgroundTaskPage(session: String, listing: BackgroundTaskListing, limit: Int,
                            cursor: String?) async throws -> BackgroundTaskPage {
        BackgroundTaskPage(tasks: [], nextCursor: nil)
    }
    func cancelBackgroundTask(session: String, id: String) async throws -> BackgroundTaskRecord {
        throw ClientError.http(409)
    }
    func readBackgroundTaskLog(session: String, id: String, offset: Int64) async throws -> BackgroundTaskLogChunk {
        let text = grownLog.flatMap { grown.withLock { $0 } ? $0 : nil } ?? log
        let settled = grownLog == nil || grown.withLock { $0 }
        let data = Data(text.utf8)
        let rest = data.count > offset ? data.subdata(in: Int(offset)..<data.count) : Data()
        return BackgroundTaskLogChunk(data: rest, offset: offset, nextOffset: Int64(data.count),
                                      size: Int64(data.count), settled: settled)
    }
}

/// Where a Log tab's output sits: a log shorter than the tab starts at its
/// top, under the header; a longer one opens on its end and stays there as
/// it grows.
@MainActor @Suite(.serialized) struct TaskLogLayoutTests {
    /// The tab's size, and where its log starts: under the 32 pt header and
    /// its rule, inside the log's 12 pt padding.
    private static let size = NSSize(width: 480, height: 300)
    private static let logTop: CGFloat = 33 + 12
    private static let logBottom: CGFloat = size.height - 12

    private static func lines(_ count: Int) -> String {
        (1...count).map { "line \($0)\n" }.joined()
    }

    private func session(_ tasks: [BackgroundTaskRecord]?) -> SessionExcerpt {
        var value = SessionExcerpt(id: "s", title: "Tasks", sourceTitle: "", model: "m", thinking: "high",
                                   workspace: "Test", date: "", messages: [])
        value.tasks = tasks
        return value
    }

    /// The tab of task "dev" of a store reading its log from `server`,
    /// shown in a window, and the window to close.
    private func show(_ server: LogServer) async throws -> (SessionStore, NSHostingView<AnyView>, NSWindow) {
        let store = SessionStore(fixture: Fixture(sessions: [session(nil)]), client: server)
        store.attach()
        try await eventually { await server.ready() }
        let task = BackgroundTaskRecord(id: "task_1", sessionID: "s", key: "dev", command: "make dev", status: "running",
                                        exitCode: nil, signal: nil, cancelledBy: nil,
                                        startedAt: "2026-11-01T12:00:00Z", completedAt: nil)
        await server.emit(session([task]))
        try await eventually { store.selected?.latestTask(key: "dev") != nil }
        let theme = MicaTheme(dark: false)
        let host = NSHostingView(rootView: AnyView(TaskLogPane(state: store, key: "dev")
            .environment(\.mica, theme).environment(\.colorScheme, .light)))
        host.sizingOptions = []
        let window = NSWindow(testContentRect: NSRect(origin: .zero, size: Self.size))
        window.contentView = host
        window.orderFront(nil)
        return (store, host, window)
    }

    /// The vertical extents, in points from the tab's top, of the output
    /// drawn in its log: rows whose left half differs from the surface,
    /// which shows three quarters of the way across.
    private func ink(_ host: NSView) -> (top: CGFloat, bottom: CGFloat)? {
        host.layoutSubtreeIfNeeded()
        host.window?.displayIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.bitmapData, bitmap.bitsPerSample == 8 else { return nil }
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let samples = bitmap.bitsPerPixel / 8, row = bitmap.bytesPerRow
        func inked(_ y: Int) -> Bool {
            let surface = y * row + bitmap.pixelsWide * 3 / 4 * samples
            return (0..<bitmap.pixelsWide / 2).contains { x in
                let pixel = y * row + x * samples
                return (0..<3).contains { abs(Int(data[pixel + $0]) - Int(data[surface + $0])) > 24 }
            }
        }
        let rows = (Int(34 * scale)..<bitmap.pixelsHigh).filter(inked)
        guard let first = rows.first, let last = rows.last else { return nil }
        return (CGFloat(first) / scale, CGFloat(last + 1) / scale)
    }

    /// Waits until the log draws `condition`, and returns where it drew.
    private func drawn(_ host: NSView, _ condition: ((top: CGFloat, bottom: CGFloat)) -> Bool) async throws
        -> (top: CGFloat, bottom: CGFloat) {
        var last: (top: CGFloat, bottom: CGFloat)?
        try await eventually {
            last = ink(host)
            return last.map(condition) ?? false
        }
        return try #require(last, "no output drawn")
    }

    @Test func aShortLogStartsAtTheTopOfTheTab() async throws {
        let server = LogServer(log: Self.lines(3))
        let (store, host, window) = try await show(server)
        defer { window.close(); store.detach() }
        // Three 12 pt lines, from the top of the log.
        let ink = try await drawn(host) { $0.bottom - $0.top > 30 }
        #expect(ink.top >= Self.logTop && ink.top <= Self.logTop + 6, "output from \(ink.top)")
        #expect(ink.bottom <= Self.logTop + 3 * 16, "output to \(ink.bottom)")
    }

    @Test func aLongLogOpensOnItsEnd() async throws {
        let server = LogServer(log: Self.lines(100))
        let (store, host, window) = try await show(server)
        defer { window.close(); store.detach() }
        let ink = try await drawn(host) { $0.bottom > Self.logBottom - 16 }
        #expect(ink.bottom <= Self.logBottom, "output to \(ink.bottom)")
        #expect(ink.top < 34 + 16, "output from \(ink.top)")
    }

    @Test func aShortLogThatGrowsPastTheTabFollowsItsEnd() async throws {
        let server = LogServer(log: Self.lines(2), grownLog: Self.lines(100))
        let (store, host, window) = try await show(server)
        defer { window.close(); store.detach() }
        let short = try await drawn(host) { $0.bottom - $0.top > 15 }
        #expect(short.top >= Self.logTop && short.top <= Self.logTop + 6, "output from \(short.top)")
        #expect(short.bottom <= Self.logTop + 2 * 16, "output to \(short.bottom)")
        server.grown.withLock { $0 = true }
        let grown = try await drawn(host) { $0.bottom > Self.logBottom - 16 }
        #expect(grown.bottom <= Self.logBottom, "output to \(grown.bottom)")
    }
}
