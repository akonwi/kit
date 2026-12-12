import Foundation
import KitClient
import Observation

/// A line `kit server update --json` prints (ADR 0079): progress, then the
/// outcome. Fields `kit` adds later are ignored.
struct KitServerUpdateLine: Decodable, Equatable, Sendable {
    enum Kind: String, Decodable, Sendable { case progress, result }

    let type: Kind
    /// A progress line's step: checking, downloading, verifying or
    /// installing.
    var phase: String?
    var received: Int64?
    var total: Int64?
    /// A result line's outcome, such as installed, up-to-date or failed.
    var outcome: String?
    /// The home's next version when the update began.
    var next: String?
    /// The next version's session protocol.
    var `protocol`: Int?
    /// The update's version: downloading, installed or available.
    var version: String?
    /// A newer Kit Server that only a newer Kit for Mac brings.
    var needsApp: String?
    var error: String?
    /// The step a failed update stopped at.
    var reason: String?

    /// The line `text` holds, or nil for anything else `kit` printed.
    static func parse(_ text: some StringProtocol) -> KitServerUpdateLine? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{") else { return nil }
        return try? JSONDecoder().decode(KitServerUpdateLine.self, from: Data(trimmed.utf8))
    }

    /// Whether this is a result `kit server update --protocol
    /// protocolVersion` prints when it exits with `status`: 0 when it ran to
    /// an answer, 1 when it failed, and 3 when another update was running.
    /// An answer that acts on the home names the version and protocol.
    func isResult(exitingWith status: Int32, protocolVersion: Int) -> Bool {
        guard type == .result, let outcome else { return false }
        let onProtocol = self.protocol == protocolVersion
        func named(_ value: String?) -> Bool { !(value ?? "").isEmpty }
        switch outcome {
        case "installed", "available": return status == 0 && onProtocol && named(version)
        case "up-to-date": return status == 0 && onProtocol
        case "needs-newer-app": return status == 0 && onProtocol && named(needsApp)
        case "other-protocol": return status == 0
        case "failed", "feed-unavailable", "not-installed": return status == 1
        case "in-progress": return status == 3
        default: return false
        }
    }
}

/// Runs `kit server update` for the app.
protocol KitServerUpdateCommand: Sendable {
    /// Checks for and installs a Kit Server update on `protocolVersion`,
    /// taking release candidates when `beta`. `progress` receives each
    /// progress line as `kit` prints it. Returns the result line, or nil when
    /// `kit` printed none it could have exited with, as a `kit` without the
    /// command doesn't.
    func update(protocolVersion: Int, beta: Bool,
                progress: @escaping @Sendable (KitServerUpdateLine) -> Void) async throws -> KitServerUpdateLine?
}

/// Runs the included `kit server update --json`, which updates its home's
/// Kit Server.
struct LiveKitServerUpdateCommand: KitServerUpdateCommand {
    let server: IncludedKitServer
    /// A download is at most 128 MB, read at whatever speed the network
    /// gives.
    var timeout: TimeInterval = 30 * 60

    func update(protocolVersion: Int, beta: Bool,
                progress: @escaping @Sendable (KitServerUpdateLine) -> Void) async throws -> KitServerUpdateLine? {
        var arguments = ["server", "update", "--json", "--protocol", String(protocolVersion)]
        if beta { arguments.append("--beta") }
        let lines = LineSplitter { text in
            if let line = KitServerUpdateLine.parse(text), line.type == .progress { progress(line) }
        }
        let result = try await runProcess(server.executable, arguments, environment: server.environment,
                                          timeout: timeout, stdoutOnly: true, output: { lines.append($0) })
        let line = result.stdout.split(whereSeparator: \.isNewline).compactMap(KitServerUpdateLine.parse)
            .last { $0.type == .result }
        guard let line, line.isResult(exitingWith: result.status, protocolVersion: protocolVersion) else { return nil }
        return line
    }
}

/// Splits streamed output into lines.
private final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ""
    private let line: @Sendable (String) -> Void

    init(_ line: @escaping @Sendable (String) -> Void) { self.line = line }

    func append(_ text: String) {
        let complete = lock.withLock { () -> [String] in
            pending += text
            var lines = pending.components(separatedBy: "\n")
            pending = lines.removeLast()
            return lines
        }
        complete.forEach(line)
    }
}

/// This Mac's Kit Server updates between Kit for Mac releases (ADR 0079).
/// With each scheduled check and Check Now, the app runs its included
/// `kit server update`, which installs a newer Kit Server on the app's
/// session protocol as the version waiting for a restart. It never
/// restarts the server.
@MainActor @Observable
final class KitServerUpdater {
    static let shared = KitServerUpdater()

    /// Why an update of a chosen version failed, as `kit` reports it.
    enum Reason: String, Equatable, Sendable {
        case download, digest, release, signature, changed, install, other
    }

    enum State: Equatable {
        case idle
        /// Downloading, verifying or installing `version`, with the
        /// download's fraction while it downloads.
        case downloading(version: String, progress: Double?)
        /// An update of `version` that failed; the home is as it was.
        case failed(version: String, reason: Reason, message: String)
    }

    private(set) var state = State.idle
    /// A newer Kit Server that only a newer Kit for Mac brings, as the last
    /// check found.
    private(set) var needsApp: String?

    @ObservationIgnored private let command: (any KitServerUpdateCommand)?
    @ObservationIgnored private let protocolVersion: Int
    @ObservationIgnored private let betas: @MainActor () -> Bool
    @ObservationIgnored private let installed: @MainActor () async -> Void
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var schedule: Task<Void, Never>?
    /// The run whose progress the state shows; a line from an earlier run,
    /// or one arriving after its run's outcome, is dropped.
    @ObservationIgnored private var currentRun = 0
    @ObservationIgnored private var acceptsProgress = false

    /// `betas` reads Get beta updates; `installed` runs once a version is
    /// installed, so the server's status shows it waiting.
    init(command: (any KitServerUpdateCommand)? = KitServerUpdater.liveCommand(),
         protocolVersion: Int = kitWireVersion,
         betas: @escaping @MainActor () -> Bool = { AppUpdater.shared.betas },
         installed: @escaping @MainActor () async -> Void = { await KitServerModel.shared.refresh() }) {
        self.command = command
        self.protocolVersion = protocolVersion
        self.betas = betas
        self.installed = installed
    }

    /// The included Kit Server's `kit` when it is a release, which alone
    /// updates its home; development and channel builds never check.
    static func liveCommand(included: IncludedKitServer? = KitServerModel.shared.included) -> (any KitServerUpdateCommand)? {
        guard let included, included.channel == nil, IncludedKitServer.isRelease(included.version) else { return nil }
        return LiveKitServerUpdateCommand(server: included)
    }

    /// Whether this build updates its Kit Server.
    var updates: Bool { command != nil }

    /// Checks now and every two hours while the app runs, as Kit for Mac's
    /// own checks do.
    func start() {
        guard command != nil, schedule == nil else { return }
        schedule = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: KitReleases.checkInterval)
            }
        }
    }

    /// Checks for and installs an update, unless a check already runs, and
    /// returns when it has.
    func check() async {
        guard let command else { return }
        if let running {
            await running.value
            return
        }
        // The run lets go of `running` before its outcome shows, so Try
        // Again on a failure starts a new run.
        let task = Task {
            let line = await run(command)
            running = nil
            finished(line)
        }
        running = task
        await task.value
    }

    /// The Kit Server panel's Try Again.
    func retry() async {
        if case .failed(let version, _, _) = state { state = .downloading(version: version, progress: nil) }
        await check()
    }

    private func run(_ command: any KitServerUpdateCommand) async -> KitServerUpdateLine? {
        currentRun += 1
        let run = currentRun
        acceptsProgress = true
        let line: KitServerUpdateLine?
        do {
            line = try await command.update(protocolVersion: protocolVersion, beta: betas()) { [weak self] progress in
                Task { @MainActor in self?.progressed(progress, run: run) }
            }
        } catch {
            line = nil
        }
        acceptsProgress = false
        return line
    }

    private func progressed(_ line: KitServerUpdateLine, run: Int) {
        guard acceptsProgress, run == currentRun, let version = line.version, !version.isEmpty else { return }
        switch line.phase {
        case "downloading":
            let fraction = line.total.flatMap { total in
                total > 0 ? min(1, Double(line.received ?? 0) / Double(total)) : nil
            }
            // Redraw at whole percents.
            state = .downloading(version: version, progress: fraction.map { ($0 * 100).rounded(.down) / 100 })
        case "verifying", "installing":
            state = .downloading(version: version, progress: nil)
        default:
            break
        }
    }

    /// Records an update's outcome. A check that couldn't reach the feed,
    /// found nothing, or found the home on another protocol shows nothing,
    /// as a failed app check doesn't (ADR 0048).
    private func finished(_ line: KitServerUpdateLine?) {
        guard let line else {
            state = .idle
            return
        }
        switch line.outcome {
        case "installed", "up-to-date", "needs-newer-app", "available":
            needsApp = line.needsApp
        default:
            break
        }
        if line.outcome == "failed", let version = line.version, !version.isEmpty {
            state = .failed(version: version, reason: Reason(rawValue: line.reason ?? "") ?? .other,
                            message: line.error ?? "")
            return
        }
        state = .idle
        if line.outcome == "installed" {
            Task { await installed() }
        }
    }
}

extension KitServerUpdater.Reason {
    /// What went wrong, in one sentence, as the Kit Server panel says it.
    var sentence: String {
        switch self {
        case .download: "The download didn’t finish."
        case .digest: "It didn’t match the digest GitHub lists."
        case .release: "GitHub doesn’t list it as the update feed does."
        case .signature: "It isn’t Kit’s notarized Kit Server."
        case .changed: "A newer Kit Server came out meanwhile."
        case .install, .other: "Kit couldn’t install it."
        }
    }
}

extension IncludedKitServer {
    /// The environment its `kit` runs with: its Kit home named explicitly.
    /// A kit bound to a channel reads `KIT_DEV_HOME` and ignores `KIT_HOME`
    /// (ADR 0047); a release kit reads `KIT_HOME`.
    var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["KIT_HOME"] = home.path
        if channel != nil { environment["KIT_DEV_HOME"] = home.path }
        return environment
    }
}
