import Foundation
import KitClient
import Observation

/// The Kit Server this app includes (ADR 0076) and the Kit home it serves.
/// An app without one, such as a Kit Dev build bound to no channel, never
/// installs, starts, or restarts a server.
struct IncludedKitServer: Equatable, Sendable {
    /// The `kit` inside `Contents/Helpers/Server.kit`.
    let executable: URL
    /// Its version: a release such as `0.69.0`, a release candidate such as
    /// `0.74.0-rc.1`, which only a beta includes, or `dev`.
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
        let release = isRelease(version) && channel == nil
        if !release, sameDirectory(home, defaultHome) { return nil }
        return IncludedKitServer(executable: executable, version: version, channel: channel, home: home)
    }

    /// Whether `version` names a CLI release, `X.Y.Z`, or a release
    /// candidate, `X.Y.Z-rc.N`, which is a release build too (ADR 0079).
    static func isRelease(_ version: String) -> Bool {
        let pieces = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard ReleaseVersion(String(pieces[0])) != nil else { return false }
        guard pieces.count == 2 else { return true }
        let candidate = pieces[1]
        guard candidate.hasPrefix("rc.") else { return false }
        let number = candidate.dropFirst(3)
        return !number.isEmpty && number.allSatisfy { $0.isASCII && $0.isNumber } && !number.hasPrefix("0")
            && Int(number) != nil
    }

    /// Whether `a` and `b` name one directory, through symlinks and in any
    /// case, as on a case-insensitive volume, or as the same file.
    static func sameDirectory(_ a: URL, _ b: URL) -> Bool {
        let first = a.standardizedFileURL.resolvingSymlinksInPath(), second = b.standardizedFileURL.resolvingSymlinksInPath()
        if first.path.lowercased() == second.path.lowercased() { return true }
        let key = URLResourceKey.fileResourceIdentifierKey
        guard let one = try? first.resourceValues(forKeys: [key]).fileResourceIdentifier,
              let other = try? second.resourceValues(forKeys: [key]).fileResourceIdentifier else { return false }
        return one.isEqual(other)
    }

    /// The installed versions, whose servers the app started.
    var versions: URL { home.appendingPathComponent("server/Versions", isDirectory: true) }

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
    /// The server's process.
    let pid: Int32
    /// Whether the server runs a Kit Server version installed in its home,
    /// which a start by Kit for Mac or its kit runs. A server another kit
    /// started, such as Homebrew's, is never restarted automatically.
    var installed = false
    /// The server's executable, when it could be read.
    var executable: URL?

    private enum CodingKeys: String, CodingKey {
        case kitVersion, protocolVersion, waitingVersion, environmentWarning, activity, pid
    }

    init(kitVersion: String, protocolVersion: Int, waitingVersion: String? = nil,
         environmentWarning: String? = nil, activity: Activity? = nil, pid: Int32 = 0, installed: Bool = true,
         executable: URL? = nil) {
        self.kitVersion = kitVersion
        self.protocolVersion = protocolVersion
        self.waitingVersion = waitingVersion
        self.environmentWarning = environmentWarning
        self.activity = activity
        self.pid = pid
        self.installed = installed
        self.executable = executable
    }
}

/// The executable process `pid` runs, or nil when it can't be read.
func executablePath(of pid: Int32) -> URL? {
    guard pid > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return URL(fileURLWithPath: String(cString: buffer))
}

/// Whether `executable` is inside `directory`, through symlinks.
func isInside(_ executable: URL, _ directory: URL) -> Bool {
    let path = executable.resolvingSymlinksInPath().path
    let root = directory.resolvingSymlinksInPath().path
    return path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
}

/// A restart the app asks for.
enum KitServerRestart: Equatable, Sendable {
    /// Restarts whatever server runs, as the user asked.
    case now
    /// Restarts the server running as `pid`, once no session is working or
    /// waiting on the user. Another server, started since `pid` was checked,
    /// keeps running.
    case ifIdle(pid: Int32)
}

/// How a restart ended.
enum KitServerRestartOutcome: Equatable, Sendable {
    case restarted
    /// A restart only when idle found work running, or another server; the
    /// server keeps running.
    case keptRunning
    case failed(String)
}

/// What the app asks of its Kit Server, which the included `kit` does.
protocol KitServerCommands: Sendable {
    /// The running server, or nil when none runs. Throws when `kit` fails
    /// for another reason.
    func status() async throws -> KitServerStatus?
    /// Starts the server when none runs.
    func start() async throws
    /// Stops the server and starts the version a start runs.
    func restart(_ request: KitServerRestart) async -> KitServerRestartOutcome
}

/// A failed `kit` command, with the line it printed last.
struct KitServerCommandError: Error, Equatable, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Runs the included `kit` with its Kit home named explicitly.
struct LiveKitServerCommands: KitServerCommands {
    /// How long each command may take before `kit` is stopped, and how long
    /// stopping may take.
    struct Timeouts: Sendable {
        var status: TimeInterval = 60
        var start: TimeInterval = 90
        var restart: TimeInterval = 120
        var grace: TimeInterval = 5
    }

    let server: IncludedKitServer
    var timeouts = Timeouts()

    func status() async throws -> KitServerStatus? {
        let result = try await run(["server", "status", "--json"], timeout: timeouts.status)
        guard result.status == 0 else {
            if result.stderr.hasPrefix("server unavailable") { return nil }
            throw KitServerCommandError(message: result.lastLine)
        }
        var status: KitServerStatus
        do {
            status = try JSONDecoder().decode(KitServerStatus.self, from: Data(result.stdout.utf8))
        } catch {
            throw KitServerCommandError(message: "kit server status printed an unreadable report")
        }
        status.executable = executablePath(of: status.pid)
        status.installed = status.executable.map { isInside($0, server.versions) } ?? false
        return status
    }

    func start() async throws {
        let result = try await run(["server", "start"], timeout: timeouts.start)
        guard result.status == 0 else { throw KitServerCommandError(message: result.lastLine) }
    }

    func restart(_ request: KitServerRestart) async -> KitServerRestartOutcome {
        var arguments = ["server", "restart"]
        if case .ifIdle(let pid) = request { arguments += ["--if-idle", "--pid", String(pid)] }
        do {
            let result = try await run(arguments, timeout: timeouts.restart)
            switch result.status {
            case 0: return .restarted
            // kit's restartRefusedExit: the server keeps running.
            case 3 where request != .now: return .keptRunning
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

    /// Runs `kit` with `arguments` and its Kit home, as `runProcess` does.
    private func run(_ arguments: [String], timeout: TimeInterval) async throws -> Result {
        try await runProcess(server.executable, arguments, environment: server.environment, timeout: timeout,
                             grace: timeouts.grace)
    }
}

/// Runs `executable` with `arguments` and its input closed. After `timeout`
/// seconds it is asked to stop, then killed; a run that still hasn't ended,
/// such as one whose pipes a child holds open, ends without its output soon
/// after. Cancelling the task stops it the same way. `output` receives what
/// it prints, as it prints it, from stdout alone with `stdoutOnly`, which
/// keeps stderr out of stdout's lines. With `outputFile`, what it prints goes to
/// that file instead, and the run ends when it exits, even while a process
/// it started keeps the file open. Nothing waits on Swift's cooperative pool.
func runProcess(_ executable: URL, _ arguments: [String], environment: [String: String],
                directory: URL? = nil, timeout: TimeInterval, grace: TimeInterval = 5,
                outputFile: URL? = nil, stdoutOnly: Bool = false,
                output: (@Sendable (String) -> Void)? = nil) async throws -> LiveKitServerCommands.Result {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.environment = environment
    if let directory { process.currentDirectoryURL = directory }
    process.standardInput = FileHandle.nullDevice
    let run: ProcessRun
    if let outputFile {
        guard FileManager.default.createFile(atPath: outputFile.path, contents: nil),
              let file = try? FileHandle(forWritingTo: outputFile) else {
            throw KitServerCommandError(message: "Kit couldn’t create \(outputFile.path)")
        }
        process.standardOutput = file
        process.standardError = file
        run = ProcessRun(process: process, stdout: nil, stderr: nil, grace: grace, printed: nil, printsErrors: false)
    } else {
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        run = ProcessRun(process: process, stdout: stdout, stderr: stderr, grace: grace, printed: output,
                         printsErrors: !stdoutOnly)
    }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            run.start(timeout: timeout, continuation: continuation)
        }
    } onCancel: {
        run.stop()
    }
}

/// One run of a process: it collects output and resumes its continuation
/// exactly once, when the process has exited and its pipes, if any, have
/// ended, or when stopping it has taken too long.
private final class ProcessRun: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private let stdout: Pipe?
    private let stderr: Pipe?
    private var output = Data(), errors = Data()
    private var outputEnded = false, errorsEnded = false, exited = false, stopping = false
    private var continuation: CheckedContinuation<LiveKitServerCommands.Result, Error>?

    /// How long `kit` has to stop after being asked before it is killed, and
    /// the run to end after that.
    private let grace: TimeInterval
    private let printed: (@Sendable (String) -> Void)?
    /// Whether `printed` receives stderr as well as stdout.
    private let printsErrors: Bool

    init(process: Process, stdout: Pipe?, stderr: Pipe?, grace: TimeInterval, printed: (@Sendable (String) -> Void)?,
         printsErrors: Bool) {
        (self.process, self.stdout, self.stderr, self.grace, self.printed) = (process, stdout, stderr, grace, printed)
        self.printsErrors = printsErrors
        (outputEnded, errorsEnded) = (stdout == nil, stderr == nil)
    }

    func start(timeout: TimeInterval, continuation: CheckedContinuation<LiveKitServerCommands.Result, Error>) {
        let cancelled = lock.withLock { () -> Bool in
            self.continuation = continuation
            return stopping
        }
        // Stopped before it started: kit never runs.
        if cancelled {
            finish(.failure(CancellationError()))
            return
        }
        stdout?.fileHandleForReading.readabilityHandler = { [weak self] handle in self?.read(handle, errors: false) }
        stderr?.fileHandleForReading.readabilityHandler = { [weak self] handle in self?.read(handle, errors: true) }
        process.terminationHandler = { [weak self] _ in self?.update { $0.exited = true } }
        do {
            try process.run()
        } catch {
            finish(.failure(error))
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.stop() }
    }

    /// Asks `kit` to stop, kills it after the grace period, and ends the run
    /// after another. Before `start`, it keeps `kit` from running.
    func stop() {
        let first = lock.withLock { () -> Bool in
            defer { stopping = true }
            return !stopping && continuation != nil
        }
        guard first else { return }
        // A process not yet launched is killed after the grace period.
        if process.isRunning { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + self.grace) { [weak self] in
            guard let self else { return }
            if self.process.isRunning { kill(self.process.processIdentifier, SIGKILL) }
            DispatchQueue.global().asyncAfter(deadline: .now() + self.grace) { [weak self] in
                guard let self else { return }
                let name = self.process.executableURL?.lastPathComponent ?? "kit"
                self.finish(.failure(KitServerCommandError(message: "\(name) didn’t finish in time")))
            }
        }
    }

    private func read(_ handle: FileHandle, errors isErrors: Bool) {
        let data = handle.availableData
        if data.isEmpty {
            handle.readabilityHandler = nil
        } else if !isErrors || printsErrors {
            printed?(String(decoding: data, as: UTF8.self))
        }
        update {
            if data.isEmpty {
                if isErrors { $0.errorsEnded = true } else { $0.outputEnded = true }
            } else if isErrors {
                $0.errors.append(data)
            } else {
                $0.output.append(data)
            }
        }
    }

    /// Changes the run's state, then finishes it once everything has ended.
    private func update(_ change: (ProcessRun) -> Void) {
        let done = lock.withLock { () -> Bool in
            change(self)
            return exited && outputEnded && errorsEnded
        }
        guard done else { return }
        finish(.success(LiveKitServerCommands.Result(status: process.terminationStatus,
                                                     stdout: lock.withLock { String(decoding: output, as: UTF8.self) },
                                                     stderr: lock.withLock { String(decoding: errors, as: UTF8.self) })))
    }

    private func finish(_ result: Result<LiveKitServerCommands.Result, Error>) {
        guard let continuation = lock.withLock({ () -> CheckedContinuation<LiveKitServerCommands.Result, Error>? in
            defer { self.continuation = nil }
            return self.continuation
        }) else { return }
        stdout?.fileHandleForReading.readabilityHandler = nil
        stderr?.fileHandleForReading.readabilityHandler = nil
        continuation.resume(with: result)
    }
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
    /// A restart the user confirmed while another command ran.
    @ObservationIgnored private var pendingRestart = false

    init(included: IncludedKitServer? = IncludedKitServer.find(), commands: (any KitServerCommands)? = nil,
         defaults: UserDefaults = .standard, idleCheckInterval: Duration = .seconds(30)) {
        self.included = included
        self.commands = commands ?? included.map { LiveKitServerCommands(server: $0) }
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
        if await runPending() { return }
        await considerIdleRestart()
    }

    /// Runs a restart or start asked for while another command ran, and
    /// tells whether it did.
    @discardableResult
    private func runPending() async -> Bool {
        if pendingRestart {
            pendingRestart = false
            await restart(.now)
            return true
        }
        if pendingStart {
            pendingStart = false
            await refresh(startIfStopped: true)
            return true
        }
        return false
    }

    /// Starts the server again after a failure, unless one runs.
    func tryAgain() async {
        phase = .idle
        await refresh(startIfStopped: true)
    }

    /// Restarts the server now, as the user asked, once a command already
    /// running ends. It stops what is running there.
    func restart() async {
        guard !busy else {
            pendingRestart = true
            return
        }
        await restart(.now)
    }

    private func restart(_ request: KitServerRestart) async {
        guard let commands, !busy else { return }
        busy = true
        await restartOnce(commands, request)
        busy = false
        await runPending()
    }

    private func restartOnce(_ commands: any KitServerCommands, _ request: KitServerRestart) async {
        let target = status?.waitingVersion
        phase = .restarting(from: status?.kitVersion, to: target)
        let outcome = await commands.restart(request)
        let after = try? await commands.status()
        record(after)
        switch outcome {
        case .restarted:
            // A restart the user confirmed meanwhile is done.
            pendingRestart = false
            phase = .idle
        case .keptRunning:
            phase = .idle
        case .failed(let reason):
            if request != .now, let target { abandonedVersion = target }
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
        guard restartsWhenIdle, phase == .idle, let status, status.installed, let waiting = status.waitingVersion,
              status.activity != nil, waiting != abandonedVersion else { return false }
        return true
    }

    /// Asks the server to stop only when idle, when the setting is on and a
    /// version waits. A server another kit started, or one too old to stop
    /// only when idle, which reports no activity, is never restarted
    /// automatically.
    private func considerIdleRestart() async {
        guard waitsForIdle, let status, let activity = status.activity, activity.idle else { return }
        await restart(.ifIdle(pid: status.pid))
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
