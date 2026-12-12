import Foundation
import Observation
import Testing
@testable import Kit

/// What the app asked `kit server update`, and what each run prints.
private actor ScriptedServerUpdate: KitServerUpdateCommand {
    struct Run {
        var progress: [KitServerUpdateLine] = []
        var result: KitServerUpdateLine?
        var fails = false
    }

    private(set) var asked: [(protocolVersion: Int, beta: Bool)] = []
    private var runs: [Run]
    /// The next run waits for `release()` after its progress.
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?

    init(_ runs: [Run]) { self.runs = runs }

    func holdTheNextRun() { holdNext = true }
    func release() { held?.resume(); held = nil }
    var holding: Bool { held != nil }

    func update(protocolVersion: Int, beta: Bool,
                progress: @escaping @Sendable (KitServerUpdateLine) -> Void) async throws -> KitServerUpdateLine? {
        asked.append((protocolVersion, beta))
        let run = runs.count > 1 ? runs.removeFirst() : runs[0]
        run.progress.forEach(progress)
        if holdNext {
            holdNext = false
            await withCheckedContinuation { held = $0 }
        }
        if run.fails { throw KitServerCommandError(message: "kit exited with status 2") }
        return run.result
    }
}

private func result(_ outcome: String, version: String? = nil, needsApp: String? = nil, error: String? = nil,
                    reason: String? = nil) -> KitServerUpdateLine {
    KitServerUpdateLine(type: .result, outcome: outcome, next: "0.71.0", version: version, needsApp: needsApp,
                        error: error, reason: reason)
}

private func downloading(_ received: Int64, of total: Int64) -> KitServerUpdateLine {
    KitServerUpdateLine(type: .progress, phase: "downloading", received: received, total: total, version: "0.71.1")
}

/// Waits until `condition` holds, as main-actor work catches up.
@MainActor private func eventually(_ condition: () async -> Bool) async {
    for _ in 0..<500 where !(await condition()) {
        try? await Task.sleep(for: .milliseconds(2))
    }
}

@MainActor
struct KitServerUpdaterTests {
    private final class Installs { var count = 0 }
    private final class Retrying: @unchecked Sendable { var task: Task<Void, Never>? }

    private func updater(_ command: ScriptedServerUpdate, betas: Bool = false, installs: Installs = Installs())
        -> KitServerUpdater {
        KitServerUpdater(command: command, protocolVersion: 53, betas: { betas }, installed: { installs.count += 1 })
    }

    @Test func anUpdateAsksForTheAppsProtocolAndBetas() async {
        let command = ScriptedServerUpdate([.init(result: result("up-to-date"))])
        await updater(command, betas: true).check()
        await updater(command).check()
        let asked = await command.asked
        #expect(asked.map(\.protocolVersion) == [53, 53])
        #expect(asked.map(\.beta) == [true, false])
    }

    @Test func aDownloadShowsItsProgressThenTheInstalledVersionWaits() async throws {
        let command = ScriptedServerUpdate([.init(
            progress: [KitServerUpdateLine(type: .progress, phase: "checking"), downloading(0, of: 200), downloading(85, of: 200)],
            result: result("installed", version: "0.71.1"))])
        await command.holdTheNextRun()
        let installs = Installs()
        let updater = updater(command, installs: installs)
        let checking = Task { await updater.check() }
        await eventually { await command.holding && updater.state == .downloading(version: "0.71.1", progress: 0.42) }
        #expect(updater.state == .downloading(version: "0.71.1", progress: 0.42))
        await command.release()
        await checking.value
        #expect(updater.state == .idle)
        await eventually { installs.count == 1 }
        #expect(installs.count == 1)
    }

    @Test func verifyingShowsTheDownloadWithoutAFraction() async {
        let command = ScriptedServerUpdate([.init(
            progress: [downloading(200, of: 200), KitServerUpdateLine(type: .progress, phase: "verifying", version: "0.71.1")],
            result: result("installed", version: "0.71.1"))])
        await command.holdTheNextRun()
        let updater = updater(command)
        let checking = Task { await updater.check() }
        await eventually { await command.holding && updater.state == .downloading(version: "0.71.1", progress: nil) }
        #expect(updater.state == .downloading(version: "0.71.1", progress: nil))
        await command.release()
        await checking.value
    }

    @Test func aFailedDownloadSaysWhyAndTryAgainDownloadsAgain() async {
        let command = ScriptedServerUpdate([
            .init(progress: [downloading(10, of: 200)],
                  result: result("failed", version: "0.71.1", error: "kit-server_v0.71.1_darwin_arm64.zip doesn’t match its SHA-256 digest on GitHub",
                                 reason: "digest")),
            .init(result: result("installed", version: "0.71.1")),
        ])
        let installs = Installs()
        let updater = updater(command, installs: installs)
        await updater.check()
        #expect(updater.state == .failed(version: "0.71.1", reason: .digest,
                                         message: "kit-server_v0.71.1_darwin_arm64.zip doesn’t match its SHA-256 digest on GitHub"))
        await command.holdTheNextRun()
        let retrying = Task { await updater.retry() }
        await eventually { await command.holding }
        // Try Again shows the download at once.
        #expect(updater.state == .downloading(version: "0.71.1", progress: nil))
        await command.release()
        await retrying.value
        #expect(updater.state == .idle)
        await eventually { installs.count == 1 }
        #expect(installs.count == 1)
    }

    @Test(arguments: [
        result("up-to-date"),
        result("feed-unavailable", error: "read the Kit Server feed: offline"),
        result("other-protocol"),
        result("in-progress"),
        result("not-installed", error: "no Kit Server is installed in this Kit home"),
        result("development-build"),
        // A failure before a version was chosen, as a home without a protocol.
        result("failed", error: "Kit Server 0.70.0 in ~/.kit doesn't name its session protocol"),
    ])
    func aCheckThatFindsNothingToDownloadShowsNothing(_ line: KitServerUpdateLine) async {
        let installs = Installs()
        let updater = updater(ScriptedServerUpdate([.init(result: line)]), installs: installs)
        await updater.check()
        #expect(updater.state == .idle)
        #expect(installs.count == 0)
    }

    @Test func aKitWithoutTheCommandShowsNothing() async {
        let updater = updater(ScriptedServerUpdate([.init(fails: true)]))
        await updater.check()
        #expect(updater.state == .idle)
        let silent = self.updater(ScriptedServerUpdate([.init(result: nil)]))
        await silent.check()
        #expect(silent.state == .idle)
    }

    @Test func aNewerProtocolIsRememberedUntilACheckSaysOtherwise() async {
        let command = ScriptedServerUpdate([
            .init(result: result("needs-newer-app", needsApp: "0.72.0")),
            .init(result: result("feed-unavailable")),
            .init(result: result("up-to-date")),
        ])
        let updater = updater(command)
        await updater.check()
        #expect(updater.needsApp == "0.72.0")
        await updater.check()
        #expect(updater.needsApp == "0.72.0")
        await updater.check()
        #expect(updater.needsApp == nil)
    }

    @Test func aCheckAskedForDuringAnotherWaitsForIt() async {
        let command = ScriptedServerUpdate([.init(result: result("up-to-date"))])
        await command.holdTheNextRun()
        let updater = updater(command)
        let first = Task { await updater.check() }
        await eventually { await command.holding }
        let second = Task { await updater.check() }
        await command.release()
        await first.value
        await second.value
        #expect(await command.asked.count == 1)
    }

    @Test func tryAgainAsTheFailureShowsDownloadsAgain() async throws {
        let command = ScriptedServerUpdate([
            .init(result: result("failed", version: "0.71.1", error: "the download stopped", reason: "download")),
            .init(result: result("installed", version: "0.71.1")),
        ])
        let installs = Installs()
        let updater = updater(command, installs: installs)
        // Try Again is pressed in the main-actor turn after the failure
        // shows, ahead of anything the finished run still has to do.
        let retrying = Retrying()
        withObservationTracking { _ = updater.state } onChange: {
            retrying.task = Task { @MainActor in await updater.retry() }
        }
        await updater.check()
        let task = try #require(retrying.task)
        await task.value
        #expect(await command.asked.count == 2)
        #expect(updater.state == .idle)
        await eventually { installs.count == 1 }
        #expect(installs.count == 1)
    }

    @Test func aBuildWithoutARunnableReleaseKitNeverChecks() {
        let channel = IncludedKitServer(executable: URL(fileURLWithPath: "/kit"), version: "dev", channel: "ci",
                                        home: URL(fileURLWithPath: "/tmp/kit-home"))
        #expect(KitServerUpdater.liveCommand(included: channel) == nil)
        let numberedChannel = IncludedKitServer(executable: URL(fileURLWithPath: "/kit"), version: "0.71.0", channel: "ci",
                                                home: URL(fileURLWithPath: "/tmp/kit-home"))
        #expect(KitServerUpdater.liveCommand(included: numberedChannel) == nil)
        let development = IncludedKitServer(executable: URL(fileURLWithPath: "/kit"), version: "dev", channel: nil,
                                            home: URL(fileURLWithPath: "/tmp/kit-home"))
        #expect(KitServerUpdater.liveCommand(included: development) == nil)
        #expect(KitServerUpdater.liveCommand(included: nil) == nil)
        let release = IncludedKitServer(executable: URL(fileURLWithPath: "/kit"), version: "0.71.0", channel: nil,
                                        home: URL(fileURLWithPath: "/tmp/kit-home"))
        #expect(KitServerUpdater.liveCommand(included: release) != nil)
        let candidate = IncludedKitServer(executable: URL(fileURLWithPath: "/kit"), version: "0.74.0-rc.1", channel: nil,
                                          home: URL(fileURLWithPath: "/tmp/kit-home"))
        #expect(KitServerUpdater.liveCommand(included: candidate) != nil)
        let numberedCandidateChannel = IncludedKitServer(executable: URL(fileURLWithPath: "/kit"), version: "0.74.0-rc.1",
                                                         channel: "ci", home: URL(fileURLWithPath: "/tmp/kit-home"))
        #expect(KitServerUpdater.liveCommand(included: numberedCandidateChannel) == nil)
    }
}

struct LiveKitServerUpdateCommandTests {
    private func line(_ outcome: String, protocol: Int? = 53, version: String? = nil,
                      needsApp: String? = nil) -> KitServerUpdateLine {
        KitServerUpdateLine(type: .result, outcome: outcome, next: "0.71.0", protocol: `protocol`, version: version,
                            needsApp: needsApp)
    }

    @Test func aResultIsTrustedOnlyWithTheExitAndFieldsKitGivesIt() {
        let trusted: [(KitServerUpdateLine, Int32)] = [
            (line("installed", version: "0.71.1"), 0),
            (line("available", version: "0.71.1"), 0),
            (line("up-to-date"), 0),
            (line("needs-newer-app", needsApp: "0.72.0"), 0),
            (line("other-protocol", protocol: 54), 0),
            (line("failed", protocol: nil), 1),
            (line("feed-unavailable"), 1),
            (line("not-installed", protocol: nil), 1),
            (line("in-progress", protocol: nil), 3),
        ]
        for (line, status) in trusted {
            #expect(line.isResult(exitingWith: status, protocolVersion: 53), "\(line.outcome ?? "") exiting \(status)")
        }
        let untrusted: [(KitServerUpdateLine, Int32)] = [
            // An answer from a kit that didn't exit as it does with one.
            (line("installed", version: "0.71.1"), 1),
            (line("installed", version: "0.71.1"), 15),
            (line("up-to-date"), 1),
            (line("failed"), 0),
            (line("in-progress"), 0),
            // An answer about another protocol, or missing what it names.
            (line("installed", protocol: 54, version: "0.71.1"), 0),
            (line("installed", protocol: nil, version: "0.71.1"), 0),
            (line("installed"), 0),
            (line("available", version: ""), 0),
            (line("up-to-date", protocol: 52), 0),
            (line("needs-newer-app"), 0),
            (line("needs-newer-app", protocol: 54, needsApp: "0.72.0"), 0),
            // An outcome this app doesn't know, or none.
            (line("development-build"), 0),
            (KitServerUpdateLine(type: .result), 0),
            (KitServerUpdateLine(type: .progress, outcome: "installed", protocol: 53, version: "0.71.1"), 0),
        ]
        for (line, status) in untrusted {
            #expect(!line.isResult(exitingWith: status, protocolVersion: 53), "\(line.outcome ?? "") exiting \(status)")
        }
    }

    @Test func anInstalledResultFromAKitThatFailedIsDropped() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("LiveKitServerUpdateCommandTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let kit = home.appendingPathComponent("kit")
        let script = """
        #!/bin/sh
        echo '{"type":"result","outcome":"installed","next":"0.71.0","protocol":53,"version":"0.71.1"}'
        exit 1
        """
        try Data(script.utf8).write(to: kit)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kit.path)
        let server = IncludedKitServer(executable: kit, version: "0.71.0", channel: nil, home: home)
        let line = try await LiveKitServerUpdateCommand(server: server).update(protocolVersion: 53, beta: false) { _ in }
        #expect(line == nil)
    }

    @Test func kitRunsForTheAppsOwnHomeWhateverTheAppInherited() {
        let home = URL(fileURLWithPath: "/tmp/kit-home")
        let release = IncludedKitServer(executable: URL(fileURLWithPath: "/kit"), version: "0.71.0", channel: nil, home: home)
        #expect(release.environment["KIT_HOME"] == "/tmp/kit-home")
        let channel = IncludedKitServer(executable: URL(fileURLWithPath: "/kit"), version: "dev", channel: "macos", home: home)
        #expect(channel.environment["KIT_HOME"] == "/tmp/kit-home")
        #expect(channel.environment["KIT_DEV_HOME"] == "/tmp/kit-home")
    }

    @Test func readsProgressAsKitPrintsItAndTheOutcomeLast() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("LiveKitServerUpdateCommandTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let kit = home.appendingPathComponent("kit")
        // It records its arguments and home, prints a line it doesn't know
        // to stderr, and splits a progress line across writes.
        let script = """
        #!/bin/sh
        echo "$@" > "$KIT_HOME/arguments"
        echo '{"type":"progress","phase":"checking"}'
        printf '{"type":"progress","phase":"downloading",'
        sleep 0.1
        printf '"received":5,"total":10,"version":"0.71.1"}\\n'
        echo 'kit: a warning' >&2
        echo '{"type":"result","outcome":"installed","next":"0.71.0","protocol":53,"version":"0.71.1","later":true}'
        """
        try Data(script.utf8).write(to: kit)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kit.path)
        let server = IncludedKitServer(executable: kit, version: "0.71.0", channel: nil, home: home)
        let seen = Lines()
        let line = try await LiveKitServerUpdateCommand(server: server).update(protocolVersion: 53, beta: true) { seen.add($0) }
        #expect(line == KitServerUpdateLine(type: .result, outcome: "installed", next: "0.71.0", protocol: 53, version: "0.71.1"))
        #expect(seen.lines == [KitServerUpdateLine(type: .progress, phase: "checking"),
                               KitServerUpdateLine(type: .progress, phase: "downloading", received: 5, total: 10, version: "0.71.1")])
        let arguments = try String(contentsOf: home.appendingPathComponent("arguments"), encoding: .utf8)
        #expect(arguments == "server update --json --protocol 53 --beta\n")
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [KitServerUpdateLine] = []
        func add(_ line: KitServerUpdateLine) { lock.withLock { stored.append(line) } }
        var lines: [KitServerUpdateLine] { lock.withLock { stored } }
    }
}
