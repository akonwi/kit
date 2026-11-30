import Foundation
import Testing
@testable import Kit

/// A server whose status is fixed, and which records restarts.
private actor FixedKitServer: KitServerCommands {
    private var current: KitServerStatus?
    private let afterRestart: KitServerStatus?
    private(set) var restarts = 0

    init(_ status: KitServerStatus?, afterRestart: KitServerStatus? = nil) {
        current = status
        self.afterRestart = afterRestart
    }

    func status() async throws -> KitServerStatus? { current }
    func start() async throws {}
    func restart(_ request: KitServerRestart) async -> KitServerRestartOutcome {
        restarts += 1
        current = afterRestart
        return .restarted
    }
}

/// How many times the checklist read a login shell.
private final class ShellReads: @unchecked Sendable {
    private let lock = NSLock()
    private var environments: [[String: String]]
    private(set) var count = 0

    init(_ environments: [[String: String]]) { self.environments = environments }

    func next() -> [String: String] {
        lock.withLock {
            count += 1
            return environments.count > 1 ? environments.removeFirst() : environments[0]
        }
    }
}

@MainActor
struct SetUpKitModelTests {
    private let home = URL(fileURLWithPath: "/tmp/kit-setup-model/user/.kit")
    private let userHome = URL(fileURLWithPath: "/tmp/kit-setup-model/user")
    private var included: IncludedKitServer {
        IncludedKitServer(executable: URL(fileURLWithPath: "/Applications/Kit.app/Contents/Helpers/Server.kit/Contents/MacOS/kit"),
                          version: "0.69.0", channel: nil, home: home)
    }
    /// A Homebrew prefix with Kit's formula installed from its tap, so what
    /// started the server doesn't depend on this Mac's Homebrew.
    /// One per test process, so concurrent runs don't rewrite each other's
    /// files; a setup failure stops the tests.
    private static let homebrewPrefix: URL = {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent("SetUpKitModelTests-\(ProcessInfo.processInfo.processIdentifier)/homebrew")
        let keg = prefix.appendingPathComponent("Cellar/kit/0.67.0")
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: keg.appendingPathComponent("bin"), withIntermediateDirectories: true)
            try manager.createDirectory(at: prefix.appendingPathComponent("bin"), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: keg.appendingPathComponent("bin/kit"))
            try Data(#"{"source":{"tap":"akonwi/tap"}}"#.utf8).write(to: keg.appendingPathComponent("INSTALL_RECEIPT.json"))
            try Data("#!/bin/sh\n".utf8).write(to: prefix.appendingPathComponent("bin/brew"))
            for executable in [keg.appendingPathComponent("bin/kit"), prefix.appendingPathComponent("bin/brew")] {
                try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            }
        } catch {
            fatalError("Couldn't make a Homebrew prefix for SetUpKitModelTests: \(error)")
        }
        return prefix
    }()
    private static let homebrews = KitServerStatus(
        kitVersion: "0.67.0", protocolVersion: 50, activity: .init(working: 2, waiting: 0), pid: 4242, installed: false,
        executable: homebrewPrefix.appendingPathComponent("Cellar/kit/0.67.0/bin/kit"))
    private static let kits = KitServerStatus(kitVersion: "0.69.0", protocolVersion: 52, activity: .init(working: 0, waiting: 0),
                                              pid: 4343, installed: true)
    /// A shell whose PATH finds no kit.
    private static let noKit = ["PATH": "/usr/bin:/bin"]

    private func model(_ status: KitServerStatus?, afterRestart: KitServerStatus? = nil, allowed: Bool = true,
                       shell: ShellReads = ShellReads([noKit]), defaults: UserDefaults? = nil) async -> SetUpKitModel {
        let defaults = defaults ?? UserDefaults(suiteName: "SetUpKitModelTests-\(UUID().uuidString)")!
        let server = KitServerModel(included: included, commands: FixedKitServer(status, afterRestart: afterRestart),
                                    defaults: defaults, idleCheckInterval: .seconds(3600))
        await server.refresh()
        return SetUpKitModel(server: server, allowed: allowed, userHome: userHome, shell: URL(fileURLWithPath: "/bin/zsh"),
                             readShell: { shell.next() }, defaults: defaults)
    }

    @Test func theSheetWaitsForRestoredWindowsAndBothChecks() async {
        let model = await model(Self.homebrews)
        #expect(!model.sheetPending)

        model.windowsRestored = true
        #expect(!model.sheetPending)

        await model.check()
        #expect(model.sheetPending)
    }

    @Test func theSheetShowsOncePerInstallationOnceTheUserDismissesIt() async {
        let defaults = UserDefaults(suiteName: "SetUpKitModelTests-\(UUID().uuidString)")!
        let first = await model(Self.homebrews, defaults: defaults)
        first.windowsRestored = true
        await first.check()
        #expect(first.claimSheet())
        #expect(!first.claimSheet())
        #expect(!first.sheetPending)
        first.sheetDismissed()

        let relaunched = await model(Self.homebrews, defaults: defaults)
        relaunched.windowsRestored = true
        await relaunched.check()

        #expect(!relaunched.sheetPending)
        #expect(relaunched.open)
    }

    @Test func quittingWhileTheSheetShowsShowsItAgainOnTheNextLaunch() async {
        let defaults = UserDefaults(suiteName: "SetUpKitModelTests-\(UUID().uuidString)")!
        let first = await model(Self.homebrews, defaults: defaults)
        first.windowsRestored = true
        await first.check()
        #expect(first.claimSheet())
        first.sheetClosed()

        let relaunched = await model(Self.homebrews, defaults: defaults)
        relaunched.windowsRestored = true
        await relaunched.check()

        #expect(relaunched.sheetPending)
    }

    @Test func aServerKitForMacRunsLeavesOnlyTheCommandLineOpen() async {
        let model = await model(Self.kits)
        model.windowsRestored = true
        await model.check()

        #expect(!model.serverOpen)
        #expect(model.summary == "One thing on this Mac still needs setting up.")
    }

    @Test func aBuildThatMayNotChangeTheKitCommandHasNoChecklistAndReadsNoShell() async {
        let reads = ShellReads([Self.noKit])
        let model = await model(Self.homebrews, allowed: false, shell: reads)
        model.windowsRestored = true

        await model.check()

        #expect(reads.count == 0)
        #expect(model.serverItem == nil)
        #expect(model.commandItem == nil)
        #expect(model.plan == nil)
        #expect(!model.open)
        #expect(!model.sheetPending)
    }

    @Test func theServerItemNamesWhatStartedTheServerAndAsksBeforeRestarting() async {
        let model = await model(Self.homebrews, afterRestart: Self.kits)
        let item = model.serverItem

        #expect(item?.mark == .open)
        #expect(item?.detail == "Kit 0.67.0, started by Homebrew’s kit")
        #expect(item?.note == "Restarting starts Kit Server 0.69.0 under Kit for Mac. 2 sessions are working.")
        #expect(item?.actions == [.restartNow])

        model.confirmingRestart = true
        #expect(model.serverItem?.title == "Restart Kit Server?")
        #expect(model.serverItem?.detail
            == "2 sessions are working. Restarting stops them and Kit 0.67.0, then starts Kit Server 0.69.0 under Kit for Mac.")
        #expect(model.serverItem?.actions == [.cancelRestart, .confirmRestart])

        await model.restartServer()

        #expect(!model.confirmingRestart)
        #expect(model.serverItem?.mark == .done)
        #expect(model.serverItem?.detail == "Kit Server 0.69.0, run by Kit for Mac under launchd")
        #expect(!model.serverOpen)
    }

    @Test func theCommandLineItemSaysWhatItFoundAndOffersItsAction() async {
        let model = await model(Self.kits)
        #expect(model.commandItem?.detail == "Checking your shell…")

        await model.check()

        #expect(model.commandItem?.mark == .open)
        #expect(model.commandItem?.detail == "Your shell has no kit command")
        #expect(model.commandItem?.actions == [.perform("Install kit Command…")])
    }

    @Test func aShellThatCantBeReadSaysWhyAndChecksAgain() async {
        let defaults = UserDefaults(suiteName: "SetUpKitModelTests-\(UUID().uuidString)")!
        let server = KitServerModel(included: included, commands: FixedKitServer(Self.kits), defaults: defaults,
                                    idleCheckInterval: .seconds(3600))
        let model = SetUpKitModel(server: server, allowed: true, userHome: userHome, shell: URL(fileURLWithPath: "/bin/zsh"),
                                  readShell: { throw KitServerCommandError(message: "zsh exited with status 1") }, defaults: defaults)

        await model.check()

        #expect(model.commandItem?.title == "Kit couldn’t read your shell")
        #expect(model.commandItem?.detail == "zsh exited with status 1")
        #expect(model.commandItem?.actions == [.checkAgain])
    }

    @Test func aFailedHomebrewUninstallShowsItsOutputAndTheCommandToRun() {
        let places = KitCommandPlaces(userHome: userHome, home: home, includedBundle: URL(fileURLWithPath: "/Applications/Kit.app/Contents/Helpers/Server.kit"))
        let plan = KitCommandPlan(kind: .switchFromHomebrew,
                                  steps: [.uninstallFormula(brew: URL(fileURLWithPath: "/opt/homebrew/bin/brew"))])

        let item = SetUpKitCommandItem(.failed(plan, .brewFailed(output: "Error: Permission denied")), places: places, plan: nil)
        let working = SetUpKitCommandItem(.working(plan, printed: "==> Uninstalling\nUninstalling /opt/homebrew/Cellar/kit/0.67.0...\n"),
                                          places: places, plan: nil)

        #expect(item.title == "Homebrew couldn’t uninstall kit")
        #expect(item.detail == "Nothing else changed. Run this in Terminal, then check again:")
        #expect(item.output == "Error: Permission denied")
        #expect(item.command == "brew uninstall akonwi/tap/kit")
        #expect(item.actions == [.copyCommand, .checkAgain])
        #expect(working.title == "Switching to Kit’s kit…")
        #expect(working.output == "$ brew uninstall akonwi/tap/kit\nUninstalling /opt/homebrew/Cellar/kit/0.67.0...")
    }
}

@MainActor
struct SetUpKitRestorationTests {
    @Test func theRegistrySaysWhenTheWindowsSavedAtQuitHaveOpened() async throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("windows-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let saved = UUID()
        let session = SessionIdentity(server: "local", session: "s1")
        WindowRestorationStore(url: url).update(.init(id: saved, sessions: [session], selected: session))
        let registry = SessionWindowRegistry(restoration: WindowRestorationStore(url: url),
                                             sidebarDefaults: SessionSidebarDefaults(defaults: TestDefaults.make()))
        var restored = false
        var requested: [SessionWindowRequest] = []
        registry.onRestored = { restored = true }

        registry.restoreRemaining { requested.append($0) }
        for _ in 0..<20 where requested.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try #require(requested == [SessionWindowRequest(windowID: saved)])
        // The window asked for hasn't opened yet.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!restored)

        let window = registry.model(for: requested[0])
        for _ in 0..<20 where !restored { try await Task.sleep(for: .milliseconds(50)) }

        #expect(restored)
        _ = window
    }
}
