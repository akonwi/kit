import Foundation
import KitClient
import Testing
@testable import Kit

/// What the app ran with its included `kit`.
private actor ScriptedKitServer: KitServerCommands {
    enum Call: Equatable { case status, start, restart(KitServerRestart) }

    private(set) var calls: [Call] = []
    /// Returned by each status read; the last one repeats.
    private var statuses: [KitServerStatus?]
    private var restartOutcome: KitServerRestartOutcome
    private var statusAfterRestart: KitServerStatus?
    private var startFailure: String?

    init(statuses: [KitServerStatus?], restart: KitServerRestartOutcome = .restarted,
         statusAfterRestart: KitServerStatus? = nil, startFailure: String? = nil) {
        self.statuses = statuses
        self.restartOutcome = restart
        self.statusAfterRestart = statusAfterRestart
        self.startFailure = startFailure
    }

    /// The next status read waits for `release()`.
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?

    /// The next restart waits for `release()`.
    private var holdNextRestart = false

    func holdNextStatus() { holdNext = true }
    func holdTheNextRestart() { holdNextRestart = true }
    func release() { held?.resume(); held = nil }
    var holding: Bool { held != nil }

    func status() async throws -> KitServerStatus? {
        calls.append(.status)
        if holdNext {
            holdNext = false
            await withCheckedContinuation { held = $0 }
        }
        return statuses.count > 1 ? statuses.removeFirst() : statuses[0]
    }

    func start() async throws {
        calls.append(.start)
        if let startFailure { throw KitServerCommandError(message: startFailure) }
    }

    func restart(_ request: KitServerRestart) async -> KitServerRestartOutcome {
        calls.append(.restart(request))
        if holdNextRestart {
            holdNextRestart = false
            await withCheckedContinuation { held = $0 }
        }
        if restartOutcome == .restarted { statuses = [statusAfterRestart] }
        return restartOutcome
    }

    var restarts: [Call] { calls.filter { if case .restart = $0 { true } else { false } } }
}

@MainActor
struct KitServerModelTests {
    private let included = IncludedKitServer(executable: URL(fileURLWithPath: "/Kit.app/Contents/Helpers/Server.kit/Contents/MacOS/kit"),
                                             version: "0.69.0", channel: nil,
                                             home: URL(fileURLWithPath: "/tmp/kit-home"))

    private func model(_ commands: ScriptedKitServer, restartsWhenIdle: Bool = false) -> KitServerModel {
        let defaults = UserDefaults(suiteName: "KitServerModelTests-\(UUID().uuidString)")!
        defaults.set(restartsWhenIdle, forKey: KitServerModel.restartsWhenIdleKey)
        return KitServerModel(included: included, commands: commands, defaults: defaults, idleCheckInterval: .seconds(3600))
    }

    private static let waiting = KitServerStatus(kitVersion: "0.68.0", protocolVersion: 51, waitingVersion: "0.69.0",
                                                 activity: .init(working: 0, waiting: 0), pid: 4242)
    private static let busy = KitServerStatus(kitVersion: "0.68.0", protocolVersion: 51, waitingVersion: "0.69.0",
                                              activity: .init(working: 2, waiting: 1), pid: 4242)
    private static let current = KitServerStatus(kitVersion: "0.69.0", protocolVersion: 52, activity: .init(working: 0, waiting: 0))

    @Test func theUpdateChipOffersARestartWheneverAVersionWaits() async {
        let ready = model(ScriptedKitServer(statuses: [Self.busy]))
        await ready.refresh()
        #expect(AppUpdateChip.serverRestart(ready) == "0.69.0")
        let waitsForIdle = model(ScriptedKitServer(statuses: [Self.busy]), restartsWhenIdle: true)
        await waitsForIdle.refresh()
        #expect(waitsForIdle.waitsForIdle)
        #expect(AppUpdateChip.serverRestart(waitsForIdle) == "0.69.0")
        let upToDate = model(ScriptedKitServer(statuses: [Self.current]))
        await upToDate.refresh()
        #expect(AppUpdateChip.serverRestart(upToDate) == nil)
        let restarting = model(ScriptedKitServer(statuses: [Self.busy], restart: .failed("stop server: timed out")))
        await restarting.restart()
        #expect(restarting.phase != .idle)
        #expect(AppUpdateChip.serverRestart(restarting) == nil)
        let none = KitServerModel(included: nil, commands: ScriptedKitServer(statuses: [Self.busy]),
                                  defaults: UserDefaults(suiteName: "KitServerModelTests-\(UUID().uuidString)")!)
        await none.refresh()
        #expect(AppUpdateChip.serverRestart(none) == nil)
    }

    /// With the app up to date and a version waiting, the chip reads
    /// Restart to update server; its tooltip says when idle restart will
    /// run it anyway.
    @Test func theUpdateChipSaysWhetherIdleRestartWillRunTheWaitingVersion() async {
        let off = model(ScriptedKitServer(statuses: [Self.busy]))
        await off.refresh()
        #expect(AppUpdateChip.Presentation(.idle, server: off)
            == expectedChip(.restartServer, "Restart to update server", "Restart this Mac’s Kit Server to run 0.69.0"))

        let on = model(ScriptedKitServer(statuses: [Self.busy]), restartsWhenIdle: true)
        await on.refresh()
        #expect(on.waitsForIdle)
        #expect(AppUpdateChip.Presentation(.idle, server: on)
            == expectedChip(.restartServer, "Restart to update server",
                            "Restart this Mac’s Kit Server to run 0.69.0 now, or it restarts on its own once no session is working or waiting on you"))

        let upToDate = model(ScriptedKitServer(statuses: [Self.current]), restartsWhenIdle: true)
        await upToDate.refresh()
        #expect(AppUpdateChip.Presentation(.idle, server: upToDate) == nil)
    }

    /// A version that didn't come up after an idle restart isn't tried
    /// again on its own, so once the panel's Try Again settles, the chip
    /// offers it without the idle restart in its tooltip.
    @Test func theUpdateChipOffersAnAbandonedVersionAsAManualRestart() async {
        let commands = ScriptedKitServer(statuses: [Self.waiting], restart: .failed("stop server: timed out"))
        let abandoned = model(commands, restartsWhenIdle: true)
        await abandoned.refresh()
        #expect(await commands.restarts == [.restart(.ifIdle(pid: 4242))])
        #expect(AppUpdateChip.Presentation(.idle, server: abandoned) == nil)

        await abandoned.tryAgain()
        #expect(abandoned.phase == .idle)
        #expect(!abandoned.waitsForIdle)
        #expect(AppUpdateChip.Presentation(.idle, server: abandoned)
            == expectedChip(.restartServer, "Restart to update server", "Restart this Mac’s Kit Server to run 0.69.0"))
    }

    /// The app's own update takes precedence over a waiting server version,
    /// whether or not idle restart will run it.
    @Test func theAppsOwnUpdateTakesPrecedenceOverTheServerRestart() async {
        let release = KitRelease(tag: "macos-v0.5.1", version: ReleaseVersion("0.5.1")!, notes: "- Faster tabs",
                                 url: URL(string: "https://github.com/akonwi/kit/releases/tag/macos-v0.5.1")!,
                                 publishedAt: nil, assets: [])
        let failure = AppUpdateFailure(title: "The download didn’t finish.", detail: "Try again later.")
        for restartsWhenIdle in [false, true] {
            let server = model(ScriptedKitServer(statuses: [Self.busy]), restartsWhenIdle: restartsWhenIdle)
            await server.refresh()
            #expect(AppUpdateChip.serverRestart(server) == "0.69.0")
            #expect(AppUpdateChip.Presentation(.available(release), server: server)
                == expectedChip(.available, "Update available", "See what’s new in Kit and update"))
            #expect(AppUpdateChip.Presentation(.updating(release, progress: 0.4), server: server)
                == expectedChip(.updating(progress: 0.4), "Updating…", "Downloading Kit 0.5.1"))
            #expect(AppUpdateChip.Presentation(.ready(release), server: server)
                == expectedChip(.ready, "Relaunch to update", "Quit Kit, install the update, and open it again"))
            #expect(AppUpdateChip.Presentation(.failed(release, failure), server: server)
                == expectedChip(.failed, "Update failed", "See why the update failed"))
        }
    }

    private func expectedChip(_ kind: AppUpdateChip.Presentation.Kind, _ label: String,
                              _ help: String) -> AppUpdateChip.Presentation {
        AppUpdateChip.Presentation(kind: kind, label: label, help: help)
    }

    @Test func launchingKeepsARunningServerWithAVersionWaitingRunning() async {
        let commands = ScriptedKitServer(statuses: [Self.waiting])
        let model = model(commands)

        await model.launch()
        await model.refresh()

        #expect(await commands.calls == [.status, .status])
        #expect(model.status == Self.waiting)
        #expect(model.phase == .idle)
    }

    @Test func launchingStartsTheServerOnlyWhenNoneRuns() async {
        let commands = ScriptedKitServer(statuses: [nil, Self.current])
        let model = model(commands)

        await model.launch()

        #expect(await commands.calls == [.status, .start, .status])
        #expect(model.running == true)
        #expect(model.status == Self.current)
    }

    @Test func aStartThatFailsSaysWhyAndTryAgainStartsAgain() async {
        let commands = ScriptedKitServer(statuses: [nil], startFailure: "start server: launchctl bootstrap failed")
        let model = model(commands)

        await model.launch()
        #expect(model.phase == .failed(version: nil, reason: "start server: launchctl bootstrap failed"))

        await model.tryAgain()
        #expect(await commands.calls == [.status, .start, .status, .start])
    }

    @Test func aServerTheUserStartedClearsAFailedStart() async {
        let commands = ScriptedKitServer(statuses: [nil, Self.current], startFailure: "start server: timed out")
        let model = model(commands)

        await model.launch()
        await model.refresh()

        #expect(model.phase == .idle)
        #expect(model.status == Self.current)
    }

    @Test func restartServerRestartsNowWhateverRuns() async {
        let commands = ScriptedKitServer(statuses: [Self.busy], statusAfterRestart: Self.current)
        let model = model(commands)
        await model.refresh()

        await model.restart()

        #expect(await commands.restarts == [.restart(.now)])
        #expect(model.status == Self.current)
        #expect(model.phase == .idle)
    }

    @Test func aRestartThatDoesntBringUpTheWaitingVersionSaysSo() async {
        let commands = ScriptedKitServer(statuses: [Self.waiting, nil], restart: .failed("restart server: launch timed out"))
        let model = model(commands)
        await model.refresh()

        await model.restart()

        #expect(model.phase == .failed(version: "0.69.0", reason: "restart server: launch timed out"))
        #expect(model.running == false)
    }

    @Test func anIdleServerWithAVersionWaitingRestartsOnlyWhenTheSettingIsOn() async {
        let off = ScriptedKitServer(statuses: [Self.waiting])
        await model(off).launch()
        #expect(await off.restarts.isEmpty)

        let on = ScriptedKitServer(statuses: [Self.waiting], statusAfterRestart: Self.current)
        let model = model(on, restartsWhenIdle: true)
        await model.launch()
        #expect(await on.restarts == [.restart(.ifIdle(pid: 4242))])
        #expect(model.status == Self.current)
    }

    @Test func aBusyServerWaitsForIdleWithoutBeingAskedToStop() async {
        let commands = ScriptedKitServer(statuses: [Self.busy])
        let model = model(commands, restartsWhenIdle: true)

        await model.launch()
        await model.refresh()

        #expect(await commands.restarts.isEmpty)
        #expect(model.waitsForIdle)
    }

    @Test func aServerThatTurnsBusyWhileAskedKeepsRunningAndWaitsAgain() async {
        let commands = ScriptedKitServer(statuses: [Self.waiting, Self.busy], restart: .keptRunning)
        let model = model(commands, restartsWhenIdle: true)

        await model.launch()

        #expect(await commands.restarts == [.restart(.ifIdle(pid: 4242))])
        #expect(model.phase == .idle)
        #expect(model.status == Self.busy)
        #expect(model.waitsForIdle)
    }

    @Test func aServerTooOldToReportActivityIsNeverRestartedAutomatically() async {
        let old = KitServerStatus(kitVersion: "0.67.0", protocolVersion: 51, waitingVersion: "0.69.0")
        let commands = ScriptedKitServer(statuses: [old])
        let model = model(commands, restartsWhenIdle: true)

        await model.launch()

        #expect(await commands.restarts.isEmpty)
        #expect(!model.waitsForIdle)
    }

    @Test func aWaitingVersionThatFailedAnIdleRestartIsntTriedAgainOnItsOwn() async {
        let commands = ScriptedKitServer(statuses: [Self.waiting], restart: .failed("restart server: launch timed out"))
        let model = model(commands, restartsWhenIdle: true)

        await model.launch()
        await model.tryAgain()
        await model.refresh()

        #expect(await commands.restarts == [.restart(.ifIdle(pid: 4242))])
        #expect(!model.waitsForIdle)
    }

    @Test func aServerAnotherKitStartedIsNeverRestartedAutomatically() async {
        let detached = KitServerStatus(kitVersion: "0.68.0", protocolVersion: 51, waitingVersion: "0.69.0",
                                       activity: .init(working: 0, waiting: 0), installed: false)
        let commands = ScriptedKitServer(statuses: [detached])
        let model = model(commands, restartsWhenIdle: true)

        await model.launch()
        await model.refresh()

        #expect(await commands.restarts.isEmpty)
        #expect(!model.waitsForIdle)
    }

    @Test func aRestartConfirmedWhileTheServerIsReadRunsAfterward() async throws {
        let commands = ScriptedKitServer(statuses: [Self.waiting], statusAfterRestart: Self.current)
        let model = model(commands)
        await commands.holdNextStatus()
        let reading = Task { await model.refresh() }
        for _ in 0..<200 where await !commands.holding { try await Task.sleep(for: .milliseconds(5)) }

        await model.restart()
        #expect(await commands.restarts.isEmpty)
        await commands.release()
        await reading.value

        #expect(await commands.restarts == [.restart(.now)])
        #expect(model.status == Self.current)
    }

    @Test func aRestartConfirmedDuringAnIdleRestartThatKeptTheServerRunsAfterward() async throws {
        let commands = ScriptedKitServer(statuses: [Self.waiting], restart: .keptRunning)
        let model = model(commands, restartsWhenIdle: true)
        await commands.holdTheNextRestart()
        let launching = Task { await model.launch() }
        for _ in 0..<200 where await !commands.holding { try await Task.sleep(for: .milliseconds(5)) }

        await model.restart()
        await commands.release()
        await launching.value

        #expect(await commands.restarts == [.restart(.ifIdle(pid: 4242)), .restart(.now)])
    }

    @Test func aRestartConfirmedDuringAnIdleRestartThatSucceededIsDone() async throws {
        let commands = ScriptedKitServer(statuses: [Self.waiting], statusAfterRestart: Self.current)
        let model = model(commands, restartsWhenIdle: true)
        await commands.holdTheNextRestart()
        let launching = Task { await model.launch() }
        for _ in 0..<200 where await !commands.holding { try await Task.sleep(for: .milliseconds(5)) }

        await model.restart()
        await commands.release()
        await launching.value

        #expect(await commands.restarts == [.restart(.ifIdle(pid: 4242))])
        #expect(model.status == Self.current)
    }

    @Test func turningTheSettingOnRestartsAnIdleServer() async throws {
        let commands = ScriptedKitServer(statuses: [Self.waiting], statusAfterRestart: Self.current)
        let model = model(commands)
        await model.launch()
        #expect(await commands.restarts.isEmpty)

        model.restartsWhenIdle = true
        for _ in 0..<100 where await commands.restarts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        #expect(await commands.restarts == [.restart(.ifIdle(pid: 4242))])
    }
}

struct LiveKitServerCommandsTests {
    /// A Kit home with `script` installed as a version's kit.
    private func server(_ script: String) throws -> IncludedKitServer {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("LiveKitServerCommandsTests-\(UUID().uuidString)")
        let macOS = home.appendingPathComponent("server/Versions/0.69.0/Kit Server.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let kit = macOS.appendingPathComponent("kit")
        try Data(("#!/bin/sh\n" + script).utf8).write(to: kit)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kit.path)
        return IncludedKitServer(executable: kit, version: "0.69.0", channel: nil, home: home)
    }

    @Test func readsTheStatus() async throws {
        let server = try server(#"echo "{\"kitVersion\":\"0.69.0\",\"protocolVersion\":52,\"pid\":$$,\"waitingVersion\":\"0.70.0\",\"activity\":{\"working\":1,\"waiting\":0}}""#)
        let status = try #require(try await LiveKitServerCommands(server: server).status())
        #expect(status.kitVersion == "0.69.0")
        #expect(status.waitingVersion == "0.70.0")
        #expect(status.activity == .init(working: 1, waiting: 0))
    }

    @Test func aProcessIsInsideTheDirectoryItsExecutableIsIn() throws {
        let executable = try #require(executablePath(of: getpid()))
        let directory = executable.deletingLastPathComponent().deletingLastPathComponent()
        #expect(isInside(executable, directory))
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("LiveKitServerCommandsTests-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        #expect(isInside(executable, link))
        #expect(!isInside(executable, FileManager.default.temporaryDirectory))
        #expect(!isInside(executable, URL(fileURLWithPath: directory.path + "-other")))
        #expect(executablePath(of: 0) == nil)
    }

    @Test func aServerOutsideTheInstalledVersionsIsAnotherKits() async throws {
        let server = try server(#"echo "{\"kitVersion\":\"0.67.0\",\"protocolVersion\":51,\"pid\":$PPID}""#)
        let status = try #require(try await LiveKitServerCommands(server: server).status())
        #expect(!status.installed)
    }

    @Test func noServerRunningReadsAsNone() async throws {
        let server = try server(#"echo "server unavailable: no daemon" >&2; exit 1"#)
        #expect(try await LiveKitServerCommands(server: server).status() == nil)
    }

    @Test func aBusyIdleRestartIsTold() async throws {
        let server = try server(#"echo "kit: the server keeps running: 1 sessions are working and 0 are waiting on you" >&2; exit 3"#)
        #expect(await LiveKitServerCommands(server: server).restart(.ifIdle(pid: 4242)) == .keptRunning)
        #expect(await LiveKitServerCommands(server: server).restart(.now)
            == .failed("the server keeps running: 1 sessions are working and 0 are waiting on you"))
    }

    @Test func anIdleRestartNamesTheServerItChecked() async throws {
        let server = try server(#"echo "$*" >&2; exit 1"#)
        #expect(await LiveKitServerCommands(server: server).restart(.ifIdle(pid: 4242))
            == .failed("server restart --if-idle --pid 4242"))
        #expect(await LiveKitServerCommands(server: server).restart(.now) == .failed("server restart"))
    }

    @Test func aCommandCancelledBeforeKitRunsNeverRunsIt() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("LiveKitServerCommandsTests-\(UUID().uuidString)")
        let server = try server("touch '\(marker.path)'\nsleep 30")
        let commands = LiveKitServerCommands(server: server, timeouts: .init(status: 300, start: 300, restart: 300, grace: 0.3))
        let started = ContinuousClock.now
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await commands.status()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        // Waiting out the timeout would take 300s. The bound leaves room for
        // a machine busy running the rest of the suite.
        #expect(ContinuousClock.now - started < .seconds(120))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func aKitThatIgnoresStoppingAndLeavesItsPipesOpenStillEnds() async throws {
        // It ignores SIGTERM, and a child keeps its pipes open after SIGKILL.
        let held = FileManager.default.temporaryDirectory.appendingPathComponent("LiveKitServerCommandsTests-held-\(UUID().uuidString)")
        try Data().write(to: held)
        defer { try? FileManager.default.removeItem(at: held) }
        let server = try server("trap '' TERM\n\(childHoldingItsOutput(while: held))\nwhile true; do sleep 1; done")
        // The deadline leaves the shell time to start and ignore SIGTERM.
        let commands = LiveKitServerCommands(server: server, timeouts: .init(status: 1.5, start: 1.5, restart: 1.5, grace: 0.3))
        let started = ContinuousClock.now
        await #expect(throws: KitServerCommandError(message: "kit didn’t finish in time")) { try await commands.status() }
        // Waiting for the child's pipes to close would take about 300s. The
        // bound leaves room for a machine busy running the rest of the suite.
        #expect(ContinuousClock.now - started < .seconds(150))
    }
}

/// A shell command that starts a child that keeps the shell's output open
/// while `flag` exists, for at most about 300 seconds, so it ends soon after
/// a test removes `flag` and doesn't outlive the test for long.
func childHoldingItsOutput(while flag: URL) -> String {
    "(i=0; while [ -e '\(flag.path)' ] && [ $i -lt 300 ]; do sleep 1; i=$((i + 1)); done) &"
}

struct IncludedKitServerTests {
    private func app(version: String, channel: String? = nil) throws -> URL {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("IncludedKitServerTests-\(UUID().uuidString)/Kit.app")
        let bundle = app.appendingPathComponent("Contents/Helpers/Server.kit/Contents")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": "com.akonwi.kit.server", "CFBundleShortVersionString": version]
        if let channel { info["KitChannel"] = channel }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Info.plist"))
        let kit = bundle.appendingPathComponent("MacOS/kit")
        try Data("#!/bin/sh\n".utf8).write(to: kit)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kit.path)
        return app
    }

    private let defaultHome = URL(fileURLWithPath: "/Users/someone/.kit")
    private let channelHome = URL(fileURLWithPath: "/Users/someone/.local/state/kit/macos/home")

    @Test func aReleaseServesTheDefaultHome() throws {
        let found = try #require(IncludedKitServer.find(app: try app(version: "0.69.0"), home: defaultHome, defaultHome: defaultHome))
        #expect(found.version == "0.69.0")
        #expect(found.channel == nil)
        #expect(found.home == defaultHome)
        #expect(found.executable.lastPathComponent == "kit")
        #expect(found.log.path == "/Users/someone/.kit/logs/server.log")
    }

    @Test func aReleaseCandidateServesTheDefaultHome() throws {
        let found = try #require(IncludedKitServer.find(app: try app(version: "0.74.0-rc.1"), home: defaultHome, defaultHome: defaultHome))
        #expect(found.version == "0.74.0-rc.1")
        #expect(found.channel == nil)
        #expect(found.home == defaultHome)
    }

    @Test func onlyReleasesAndReleaseCandidatesAreReleaseVersions() {
        for version in ["0.73.0", "0.74.0-rc.1", "1.0.0-rc.12"] {
            #expect(IncludedKitServer.isRelease(version), "\(version)")
        }
        for version in ["dev", "0.74", "0.74.0-", "0.74.0-rc", "0.74.0-rc.", "0.74.0-rc.0", "0.74.0-rc.01",
                        "0.74.0-beta.1", "0.74.0-rc.1.2", "0.74.0-rc.1+build", "00.74.0-rc.1", "0.74.0-rc.99999999999999999999"] {
            #expect(!IncludedKitServer.isRelease(version), "\(version)")
        }
    }

    @Test func aChannelBuildServesItsOwnHomeOnly() throws {
        let channel = try app(version: "dev", channel: "macos")
        #expect(IncludedKitServer.find(app: channel, home: channelHome, defaultHome: defaultHome)?.channel == "macos")
        #expect(IncludedKitServer.find(app: channel, home: defaultHome, defaultHome: defaultHome) == nil)
        let releaseNumbered = try app(version: "0.69.0", channel: "macos")
        #expect(IncludedKitServer.find(app: releaseNumbered, home: defaultHome, defaultHome: defaultHome) == nil)
        let candidateNumbered = try app(version: "0.74.0-rc.1", channel: "macos")
        #expect(IncludedKitServer.find(app: candidateNumbered, home: defaultHome, defaultHome: defaultHome) == nil)
    }

    @Test func aChannelBuildNeverServesTheDefaultHomeThroughASymlinkOrAnotherCase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("IncludedKitServerTests-\(UUID().uuidString)")
        let real = root.appendingPathComponent("user/.kit")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let channel = try app(version: "dev", channel: "macos")
        #expect(IncludedKitServer.find(app: channel, home: link, defaultHome: real) == nil)
        let upper = URL(fileURLWithPath: real.path.replacingOccurrences(of: "/user/.kit", with: "/USER/.KIT"))
        #expect(IncludedKitServer.find(app: channel, home: upper, defaultHome: real) == nil)
    }

    @Test func anAppWithoutAKitServerHasNone() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("IncludedKitServerTests-\(UUID().uuidString)/Kit.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        #expect(IncludedKitServer.find(app: app, home: channelHome, defaultHome: defaultHome) == nil)
    }
}

struct KitServerPanelPresentationTests {
    private let included = IncludedKitServer(executable: URL(fileURLWithPath: "/kit"), version: "0.69.0", channel: nil,
                                             home: URL(fileURLWithPath: "/tmp/kit-home"))

    private func panel(_ status: KitServerStatus?, running: Bool? = true, phase: KitServerModel.Phase = .idle,
                       waitsForIdle: Bool = false) -> KitServerPanelPresentation {
        KitServerPanelPresentation(included: included, status: status, running: running, phase: phase, waitsForIdle: waitsForIdle)
    }

    private let waiting = KitServerStatus(kitVersion: "0.68.0", protocolVersion: 51, waitingVersion: "0.69.0",
                                          activity: .init(working: 2, waiting: 1))

    @Test func aWaitingVersionAsksForARestart() {
        let presentation = panel(waiting)
        #expect(presentation.title == "Kit Server 0.69.0 is ready: restart to use it")
        #expect(presentation.detail == "This Mac’s server runs 0.68.0. Restarting stops work running there.")
        #expect(presentation.actions == [.restart(primary: true)])
        #expect(!presentation.warning)
    }

    @Test func aWaitingVersionThatRestartsWhenIdleSaysWhatItWaitsFor() {
        let presentation = panel(waiting, waitsForIdle: true)
        #expect(presentation.title == "Kit Server 0.69.0 restarts when idle")
        #expect(presentation.detail == "2 sessions are working and 1 is waiting on you.")
        #expect(presentation.actions == [.restart(primary: false)])
    }

    @Test func anUpToDateServerOffersARestart() {
        let presentation = panel(KitServerStatus(kitVersion: "0.69.0", protocolVersion: 52, activity: .init(working: 0, waiting: 0)))
        #expect(presentation.title == "Kit Server 0.69.0")
        #expect(presentation.detail == "Running on this Mac.")
        #expect(presentation.actions == [.restart(primary: false)])
    }

    @Test func aServerUpdateDownloadingSaysWhatRunsMeanwhile() {
        let running = KitServerStatus(kitVersion: "0.71.0", protocolVersion: 53, activity: .init(working: 0, waiting: 0))
        let presentation = KitServerPanelPresentation(included: included, status: running, running: true, phase: .idle,
                                                      waitsForIdle: false,
                                                      update: .downloading(version: "0.71.1", progress: 0.42))
        #expect(presentation.title == "Downloading Kit Server 0.71.1…")
        #expect(presentation.detail == "This Mac’s server runs 0.71.0 until you restart it.")
        #expect(presentation.working)
        #expect(presentation.progress == 0.42)
        #expect(presentation.actions.isEmpty)
        #expect(!presentation.warning)
    }

    @Test func aServerUpdateThatFailedSaysWhyAndOffersTryAgain() {
        let running = KitServerStatus(kitVersion: "0.71.0", protocolVersion: 53, activity: .init(working: 0, waiting: 0))
        let presentation = KitServerPanelPresentation(
            included: included, status: running, running: true, phase: .idle, waitsForIdle: false,
            update: .failed(version: "0.71.1", reason: .digest, message: "the zip doesn’t match its SHA-256 digest on GitHub"))
        #expect(presentation.title == "Kit Server 0.71.1 couldn’t download")
        #expect(presentation.detail == "It didn’t match the digest GitHub lists. This Mac’s server keeps running 0.71.0.")
        #expect(presentation.warning)
        #expect(presentation.actions == [.retryUpdate])
        #expect(presentation.help == "the zip doesn’t match its SHA-256 digest on GitHub")
    }

    @Test func aRestartOrAStoppedServerOutranksAServerUpdate() {
        let restarting = KitServerPanelPresentation(included: included, status: waiting, running: true,
                                                    phase: .restarting(from: "0.68.0", to: "0.69.0"), waitsForIdle: false,
                                                    update: .downloading(version: "0.69.1", progress: nil))
        #expect(restarting.title == "Restarting Kit Server…")
        let stopped = KitServerPanelPresentation(included: included, status: nil, running: false, phase: .idle,
                                                 waitsForIdle: false, update: .downloading(version: "0.69.1", progress: nil))
        #expect(stopped.title == "Kit Server isn’t running")
    }

    @Test func aNewerProtocolSaysTheNextKitForMacBringsIt() {
        let running = KitServerStatus(kitVersion: "0.71.1", protocolVersion: 53, activity: .init(working: 0, waiting: 0))
        let presentation = KitServerPanelPresentation(included: included, status: running, running: true, phase: .idle,
                                                      waitsForIdle: false, needsApp: "0.72.0")
        #expect(presentation.title == "Kit Server 0.71.1")
        #expect(presentation.detail == "Running on this Mac. Kit Server 0.72.0 comes with the next Kit for Mac.")
        #expect(presentation.actions == [.restart(primary: false)])
        // A waiting version still asks for its restart.
        let ready = KitServerPanelPresentation(included: included, status: waiting, running: true, phase: .idle,
                                               waitsForIdle: false, needsApp: "0.72.0")
        #expect(ready.title == "Kit Server 0.69.0 is ready: restart to use it")
    }

    @Test(arguments: [
        (KitServerUpdater.Reason.download, "The download didn’t finish."),
        (.digest, "It didn’t match the digest GitHub lists."),
        (.release, "GitHub doesn’t list it as the update feed does."),
        (.signature, "It isn’t Kit’s notarized Kit Server."),
        (.changed, "A newer Kit Server came out meanwhile."),
        (.install, "Kit couldn’t install it."),
        (.other, "Kit couldn’t install it."),
    ])
    func eachReasonIsOneSentence(_ reason: KitServerUpdater.Reason, _ sentence: String) {
        #expect(reason.sentence == sentence)
    }

    @Test func restartingSaysWhichVersionsItStopsAndStarts() {
        let presentation = panel(waiting, phase: .restarting(from: "0.68.0", to: "0.69.0"))
        #expect(presentation.title == "Restarting Kit Server…")
        #expect(presentation.detail == "Stopping 0.68.0, then starting 0.69.0.")
        #expect(presentation.working)
        #expect(presentation.actions.isEmpty)
    }

    @Test func aFailedStartShowsTheReasonWithTheLogAndTryAgain() {
        let presentation = panel(nil, running: false, phase: .failed(version: "0.69.0", reason: "launchctl bootstrap failed: 5"))
        #expect(presentation.title == "Kit Server 0.69.0 didn’t start")
        #expect(presentation.detail == "launchctl bootstrap failed: 5")
        #expect(presentation.warning)
        #expect(presentation.actions == [.openLog, .tryAgain])
    }

    @Test func aRefusedRestartKeepsTheOldServerAndOffersItAgain() {
        let presentation = panel(waiting, running: true, phase: .failed(version: "0.69.0", reason: "stop server: timed out"))
        #expect(presentation.title == "Kit Server couldn’t restart")
        #expect(presentation.actions == [.openLog, .restart(primary: true)])
    }

    @Test func aStoppedServerOffersStart() {
        let presentation = panel(nil, running: false)
        #expect(presentation.title == "Kit Server isn’t running")
        #expect(presentation.detail == "Tabs on this Mac wait until it runs.")
        #expect(presentation.actions == [.start])
    }

    @Test func aServerAnotherKitStartedSaysItRestartsOnlyWhenAsked() {
        let detached = KitServerStatus(kitVersion: "0.67.0", protocolVersion: 51, waitingVersion: "0.69.0",
                                       activity: .init(working: 0, waiting: 0), installed: false)
        let presentation = KitServerPanelPresentation(included: included, status: detached, running: true, phase: .idle,
                                                      waitsForIdle: false, restartsWhenIdle: true)
        #expect(presentation.title == "Kit Server 0.69.0 is ready: restart to use it")
        #expect(presentation.detail
            == "This Mac’s server runs 0.67.0, which another kit started, so it restarts only when you ask. Restarting stops work running there.")
        #expect(presentation.actions == [.restart(primary: true)])
    }

    @Test func theEnvironmentWarningIsShown() {
        let status = KitServerStatus(kitVersion: "0.69.0", protocolVersion: 52,
                                     environmentWarning: "Couldn’t read zsh’s login environment: timed out")
        #expect(panel(status).environmentWarning == "Couldn’t read zsh’s login environment: timed out")
    }

    @Test(arguments: [
        (0, 0, "No session is working or waiting on you."),
        (1, 0, "1 session is working."),
        (3, 0, "3 sessions are working."),
        (0, 1, "1 session is waiting on you."),
        (0, 2, "2 sessions are waiting on you."),
        (1, 1, "1 session is working and 1 is waiting on you."),
        (2, 3, "2 sessions are working and 3 are waiting on you."),
    ])
    func countsSessionsARestartStops(working: Int, waiting: Int, sentence: String) {
        #expect(KitServerPanelPresentation.sentence(.init(working: working, waiting: waiting)) == sentence)
    }

    @Test func theConfirmationSaysWhatTheRestartStopsAndStarts() {
        #expect(KitServerPanelPresentation.confirmation(waiting)
            == "2 sessions are working and 1 is waiting on you. Restarting stops them, then starts Kit Server 0.69.0.")
        let idle = KitServerStatus(kitVersion: "0.69.0", protocolVersion: 52, activity: .init(working: 0, waiting: 0))
        #expect(KitServerPanelPresentation.confirmation(idle)
            == "No session is working or waiting on you. Restarting stops the server, then starts it again.")
        let old = KitServerStatus(kitVersion: "0.67.0", protocolVersion: 51, waitingVersion: "0.69.0")
        #expect(KitServerPanelPresentation.confirmation(old)
            == "Kit 0.67.0 can’t report whether sessions are working. Restarting stops anything running there, then starts Kit Server 0.69.0.")
    }
}

struct KitServerTabStateTests {
    private let older = ServerMismatch(serverKitVersion: "0.68.0", serverProtocol: 51, appProtocol: 52, reason: .daemonProtocolOlder)
    private let waiting = KitServerStatus(kitVersion: "0.68.0", protocolVersion: 51, waitingVersion: "0.69.0",
                                          activity: .init(working: 2, waiting: 1))

    @Test func thisMacsServerWithAVersionWaitingAsksForARestart() {
        let presentation = ServerStatePresentation(name: "local", connector: .home(DevHomeResolver.defaultHome),
                                                   status: .incompatible(older), sessionTab: true,
                                                   kitServer: waiting, appVersion: "Kit for Mac 0.12.0")
        #expect(presentation.title == "Kit Server needs a restart to finish updating")
        #expect(presentation.message
            == "Kit Server 0.69.0 is installed, but this Mac’s server still runs 0.68.0, which this app can’t use. Restarting stops work running there.")
        #expect(presentation.versions == [
            .init(label: "This app", value: "Kit for Mac 0.12.0 · protocol 52", outdated: false),
            .init(label: "Server", value: "Kit 0.68.0 · protocol 51", outdated: true),
            .init(label: "Installed", value: "Kit Server 0.69.0 · protocol 52", outdated: false),
        ])
        #expect(presentation.action == .restartKitServer(count: "2 sessions are working and 1 is waiting on you."))
    }

    @Test func anotherServerKeepsItsUpdateInstructions() {
        let presentation = ServerStatePresentation(name: "devbox", connector: .ssh("me@devbox"),
                                                   status: .incompatible(older), sessionTab: true,
                                                   kitServer: waiting, appVersion: "Kit for Mac 0.12.0")
        #expect(presentation.title == "devbox needs a newer Kit")
        #expect(presentation.action == .restart(command: "kit server restart", prompt: "After updating kit on devbox, run there:"))
    }
}
