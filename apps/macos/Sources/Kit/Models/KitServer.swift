import Foundation
import KitClient
import Observation

/// The Kit Server this app includes (ADR 0076) and the Kit home it serves.
/// An app without one, such as a Kit Dev build bound to no channel, never
/// installs, starts, or restarts a server.
struct IncludedKitServer: Equatable, Sendable {
    /// The `kit` inside `Contents/Helpers/Server.kit`.
    let executable: URL
    /// Its version: a release such as `0.69.0`, or `dev`.
    let version: String
    /// The channel a development build is bound to.
    let channel: String?
    /// The Kit home whose server it runs.
    let home: URL

    /// The Kit Server inside `app` for `home`, or nil when there is none, or
    /// when it is a development build and `home` is the shared default home,
    /// which holds production state.
    static func find(app: URL = Bundle.main.bundleURL, home: URL = DevHomeResolver.resolve(),
                     defaultHome: URL = DevHomeResolver.defaultHome) -> IncludedKitServer? {
        let bundle = app.appendingPathComponent("Contents/Helpers/Server.kit", isDirectory: true)
        let executable = bundle.appendingPathComponent("Contents/MacOS/kit")
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty else { return nil }
        let channel = (info["KitChannel"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let release = ReleaseVersion(version) != nil && channel == nil
        if !release, home.standardizedFileURL.path == defaultHome.standardizedFileURL.path { return nil }
        return IncludedKitServer(executable: executable, version: version, channel: channel, home: home)
    }

    /// The server's log, which launchd writes.
    var log: URL { home.appendingPathComponent("logs/server.log") }
}

/// A running Kit Server as `kit server status --json` reports it.
struct KitServerStatus: Equatable, Sendable, Decodable {
    /// Sessions working or waiting on the user, which a restart stops.
    struct Activity: Equatable, Sendable, Decodable {
        let working: Int
        let waiting: Int

        var idle: Bool { working == 0 && waiting == 0 }
    }

    let kitVersion: String
    let protocolVersion: Int
    /// A newer installed version that starts when the server restarts.
    let waitingVersion: String?
    /// Why the server couldn't read the login shell's environment.
    let environmentWarning: String?
    /// Nil for a server too old to report it, which may be busy.
    let activity: Activity?

    init(kitVersion: String, protocolVersion: Int, waitingVersion: String? = nil,
         environmentWarning: String? = nil, activity: Activity? = nil) {
        self.kitVersion = kitVersion
        self.protocolVersion = protocolVersion
        self.waitingVersion = waitingVersion
        self.environmentWarning = environmentWarning
        self.activity = activity
    }
}

/// How a restart ended.
enum KitServerRestartOutcome: Equatable, Sendable {
    case restarted
    /// A restart only when idle found work running; the server keeps running.
    case busy
    case failed(String)
}

/// What the app asks of its Kit Server, which the included `kit` does.
protocol KitServerCommands: Sendable {
    /// The running server, or nil when none runs. Throws when `kit` fails
    /// for another reason.
    func status() async throws -> KitServerStatus?
    /// Starts the server when none runs.
    func start() async throws
    /// Stops the server and starts the version a start runs, only when idle
    /// if `ifIdle`.
    func restart(ifIdle: Bool) async -> KitServerRestartOutcome
}

/// A failed `kit` command, with the line it printed last.
struct KitServerCommandError: Error, Equatable, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Runs the included `kit` with its Kit home named explicitly.
struct LiveKitServerCommands: KitServerCommands {
    let server: IncludedKitServer

    func status() async throws -> KitServerStatus? {
        let result = try await run(["server", "status", "--json"], timeout: 60)
        guard result.status == 0 else {
            if result.stderr.hasPrefix("server unavailable") { return nil }
            throw KitServerCommandError(message: result.lastLine)
        }
        do {
            return try JSONDecoder().decode(KitServerStatus.self, from: Data(result.stdout.utf8))
        } catch {
            throw KitServerCommandError(message: "kit server status printed an unreadable report")
        }
    }

    func start() async throws {
        let result = try await run(["server", "start"], timeout: 90)
        guard result.status == 0 else { throw KitServerCommandError(message: result.lastLine) }
    }

    func restart(ifIdle: Bool) async -> KitServerRestartOutcome {
        do {
            let result = try await run(["server", "restart"] + (ifIdle ? ["--if-idle"] : []), timeout: 120)
            switch result.status {
            case 0: return .restarted
            // kit's serverBusyExit: the server keeps running.
            case 3 where ifIdle: return .busy
            default: return .failed(result.lastLine)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    struct Result {
        let status: Int32
        let stdout: String
        let stderr: String

        /// The last line `kit` printed to stderr, without its `kit: ` prefix.
        var lastLine: String {
            let line = stderr.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            let trimmed = line.hasPrefix("kit: ") ? String(line.dropFirst(5)) : line
            return trimmed.isEmpty ? "kit exited with status \(status)" : trimmed
        }
    }

    /// Runs `kit` with `arguments`, ending it after `timeout` seconds. It
    /// waits on dispatch threads, never on Swift's cooperative pool.
    private func run(_ arguments: [String], timeout: TimeInterval) async throws -> Result {
        let process = Process()
        process.executableURL = server.executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["KIT_HOME"] = server.home.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                // Both pipes are read to their ends before waiting, so a
                // full pipe never blocks kit.
                let errors = DispatchQueue(label: "com.akonwi.kit.kit-server-stderr")
                let errorData = ReadData()
                let group = DispatchGroup()
                errors.async(group: group) { errorData.data = stderr.fileHandleForReading.readDataToEndOfFile() }
                let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                deadline.cancel()
                continuation.resume(returning: Result(status: process.terminationStatus,
                                                      stdout: String(decoding: outputData, as: UTF8.self),
                                                      stderr: String(decoding: errorData.data, as: UTF8.self)))
            }
        }
    }
}

/// Data one queue reads and another takes after a dispatch group's wait,
/// which orders the two.
private final class ReadData: @unchecked Sendable {
    var data = Data()
}

/// This Mac's Kit Server, which the app installs and starts, and restarts
/// only when the user asks or has turned on restarting when idle
/// (ADR 0076). The app never stops a server on launch, on an update of
/// its own, or on reconnecting.
@MainActor @Observable
final class KitServerModel {
    static let shared = KitServerModel()

    enum Phase: Equatable {
        case idle
        case starting
        case restarting(from: String?, to: String?)
        /// A start or restart that didn't bring up `version`.
        case failed(version: String?, reason: String)
    }

    /// The included server, or nil when the app has none for its home.
    let included: IncludedKitServer?
    /// The running server, as last read.
    private(set) var status: KitServerStatus?
    /// Whether a server ran when last read; nil until then.
    private(set) var running: Bool?
    private(set) var phase = Phase.idle

    /// Restarts a waiting version once no session is working or waiting on
    /// the user. Off unless the user turns it on.
    var restartsWhenIdle: Bool {
        get { access(keyPath: \.restartsWhenIdle); return defaults.bool(forKey: Self.restartsWhenIdleKey) }
        set {
            withMutation(keyPath: \.restartsWhenIdle) { defaults.set(newValue, forKey: Self.restartsWhenIdleKey) }
            scheduleIdleChecks()
            Task { await considerIdleRestart() }
        }
    }

    static let restartsWhenIdleKey = "RestartKitServerWhenIdle"

    /// How often the server is read while a waiting version may restart
    /// when idle.
    let idleCheckInterval: Duration

    @ObservationIgnored private let commands: (any KitServerCommands)?
    @ObservationIgnored private let defaults: UserDefaults
    /// A waiting version that didn't come up after an idle restart, which
    /// the app doesn't try again on its own.
    @ObservationIgnored private var abandonedVersion: String?
    @ObservationIgnored private var idleChecks: Task<Void, Never>?
    /// One command runs at a time.
    @ObservationIgnored private var busy = false
    /// A start asked for while another command ran.
    @ObservationIgnored private var pendingStart = false

    init(included: IncludedKitServer? = IncludedKitServer.find(), commands: (any KitServerCommands)? = nil,
         defaults: UserDefaults = .standard, idleCheckInterval: Duration = .seconds(30)) {
        self.included = included
        self.commands = commands ?? included.map(LiveKitServerCommands.init(server:))
        self.defaults = defaults
        self.idleCheckInterval = idleCheckInterval
    }

    /// Installs the included server, then starts it when no server runs.
    /// A running server, whichever started it, keeps running.
    func launch() async {
        await refresh(startIfStopped: true)
    }

    /// Reads the server again, and starts it when none runs and
    /// `startIfStopped`.
    func refresh(startIfStopped: Bool = false) async {
        guard let commands else { return }
        guard !busy else {
            if startIfStopped { pendingStart = true }
            return
        }
        busy = true
        do {
            let status = try await commands.status()
            record(status)
            if status == nil, startIfStopped {
                phase = .starting
                do {
                    try await commands.start()
                    record(try await commands.status())
                    phase = .idle
                } catch {
                    phase = .failed(version: nil, reason: error.localizedDescription)
                }
            } else if status != nil, settled(by: status) {
                phase = .idle
            }
        } catch {
            if phase == .idle || phase == .starting { phase = .failed(version: nil, reason: error.localizedDescription) }
        }
        busy = false
        if pendingStart {
            pendingStart = false
            await refresh(startIfStopped: true)
            return
        }
        await considerIdleRestart()
    }

    /// Starts the server again after a failure, unless one runs.
    func tryAgain() async {
        phase = .idle
        await refresh(startIfStopped: true)
    }

    /// Restarts the server now, as the user asked. It stops what is
    /// running there.
    func restart() async {
        await restart(ifIdle: false)
    }

    private func restart(ifIdle: Bool) async {
        guard let commands, !busy else { return }
        busy = true
        defer { busy = false }
        let target = status?.waitingVersion
        phase = .restarting(from: status?.kitVersion, to: target)
        let outcome = await commands.restart(ifIdle: ifIdle)
        let after = try? await commands.status()
        record(after)
        switch outcome {
        case .restarted:
            phase = .idle
        case .busy:
            phase = .idle
        case .failed(let reason):
            if ifIdle, let target { abandonedVersion = target }
            phase = .failed(version: target, reason: reason)
        }
    }

    /// Whether a running server ends a start in progress or a failure, as
    /// when the user started it in a terminal: one that runs and has no
    /// version waiting.
    private func settled(by status: KitServerStatus?) -> Bool {
        switch phase {
        case .starting: true
        case .failed: status?.waitingVersion == nil
        case .idle, .restarting: false
        }
    }

    private func record(_ status: KitServerStatus?) {
        self.status = status
        running = status != nil
        scheduleIdleChecks()
    }

    /// Whether the automatic setting would restart the server now.
    var waitsForIdle: Bool {
        guard restartsWhenIdle, phase == .idle, let status, let waiting = status.waitingVersion,
              status.activity != nil, waiting != abandonedVersion else { return false }
        return true
    }

    /// Asks the server to stop only when idle, when the setting is on and a
    /// version waits. A server too old to stop only when idle, which reports
    /// no activity, is never restarted automatically.
    private func considerIdleRestart() async {
        guard waitsForIdle, let activity = status?.activity, activity.idle else { return }
        await restart(ifIdle: true)
    }

    /// Reads the server again after `idleCheckInterval` while it waits to
    /// restart when idle; each read schedules the next.
    private func scheduleIdleChecks() {
        guard waitsForIdle else {
            idleChecks?.cancel()
            idleChecks = nil
            return
        }
        guard idleChecks == nil else { return }
        let interval = idleCheckInterval
        idleChecks = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled, let self else { return }
            self.idleChecks = nil
            await self.refresh()
        }
    }
}
