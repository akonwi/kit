import Foundation
import KitClient
import Testing
@testable import Kit

/// What the app ran with its included `kit`.
private actor ScriptedKitServer: KitServerCommands {
    enum Call: Equatable { case status, start, restart(ifIdle: Bool) }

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

    func status() async throws -> KitServerStatus? {
        calls.append(.status)
        return statuses.count > 1 ? statuses.removeFirst() : statuses[0]
    }

    func start() async throws {
        calls.append(.start)
        if let startFailure { throw KitServerCommandError(message: startFailure) }
    }

    func restart(ifIdle: Bool) async -> KitServerRestartOutcome {
        calls.append(.restart(ifIdle: ifIdle))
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
                                                 activity: .init(working: 0, waiting: 0))
    private static let busy = KitServerStatus(kitVersion: "0.68.0", protocolVersion: 51, waitingVersion: "0.69.0",
                                              activity: .init(working: 2, waiting: 1))
    private static let current = KitServerStatus(kitVersion: "0.69.0", protocolVersion: 52, activity: .init(working: 0, waiting: 0))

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

        #expect(await commands.restarts == [.restart(ifIdle: false)])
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
        #expect(await on.restarts == [.restart(ifIdle: true)])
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
        let commands = ScriptedKitServer(statuses: [Self.waiting, Self.busy], restart: .busy)
        let model = model(commands, restartsWhenIdle: true)

        await model.launch()

        #expect(await commands.restarts == [.restart(ifIdle: true)])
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

        #expect(await commands.restarts == [.restart(ifIdle: true)])
        #expect(!model.waitsForIdle)
    }

    @Test func turningTheSettingOnRestartsAnIdleServer() async throws {
        let commands = ScriptedKitServer(statuses: [Self.waiting], statusAfterRestart: Self.current)
        let model = model(commands)
        await model.launch()
        #expect(await commands.restarts.isEmpty)

        model.restartsWhenIdle = true
        for _ in 0..<100 where await commands.restarts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        #expect(await commands.restarts == [.restart(ifIdle: true)])
    }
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

    @Test func aChannelBuildServesItsOwnHomeOnly() throws {
        let channel = try app(version: "dev", channel: "macos")
        #expect(IncludedKitServer.find(app: channel, home: channelHome, defaultHome: defaultHome)?.channel == "macos")
        #expect(IncludedKitServer.find(app: channel, home: defaultHome, defaultHome: defaultHome) == nil)
        let releaseNumbered = try app(version: "0.69.0", channel: "macos")
        #expect(IncludedKitServer.find(app: releaseNumbered, home: defaultHome, defaultHome: defaultHome) == nil)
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
