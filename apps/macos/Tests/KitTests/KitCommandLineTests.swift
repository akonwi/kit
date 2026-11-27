import Foundation
import Testing
@testable import Kit

/// A fake user's home, Kit home, Homebrew prefix, and Trash in a temporary
/// folder. Nothing here touches the real profile, Homebrew, or Trash.
private struct FakeMac {
    let root: URL
    let userHome: URL
    let kitHome: URL
    let brewPrefix: URL
    let trash: URL
    let places: KitCommandPlaces

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kit-setup-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        userHome = root.appendingPathComponent("user")
        kitHome = userHome.appendingPathComponent(".kit")
        brewPrefix = root.appendingPathComponent("homebrew")
        trash = root.appendingPathComponent("Trash")
        let bundle = root.appendingPathComponent("Kit.app/Contents/Helpers/Server.kit")
        places = KitCommandPlaces(userHome: userHome, home: kitHome, includedBundle: bundle)
        let manager = FileManager.default
        for directory in [userHome, trash, bundle.appendingPathComponent("Contents/MacOS")] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // The home's installed version, which Current leads to.
        let version = kitHome.appendingPathComponent("server/Versions/0.69.0/Kit Server.app/Contents/MacOS")
        try manager.createDirectory(at: version, withIntermediateDirectories: true)
        try Self.executable(version.appendingPathComponent("kit"), "#!/bin/sh\necho kit 0.69.0\n")
        try manager.createSymbolicLink(atPath: kitHome.appendingPathComponent("server/Current").path,
                                       withDestinationPath: "Versions/0.69.0")
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    static func executable(_ url: URL, _ script: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// Homebrew's formula: `bin/kit` links into the Cellar, and a fake
    /// `brew` records its arguments and uninstalls it, or fails.
    func installFormula(brewFails: Bool = false, tap: String? = "akonwi/tap") throws -> (kit: URL, brew: URL, log: URL) {
        let cellar = brewPrefix.appendingPathComponent("Cellar/kit/0.67.0/bin/kit")
        try Self.executable(cellar, "#!/bin/sh\necho kit 0.67.0\n")
        if let tap {
            try Data(#"{"source":{"tap":"\#(tap)","path":"x"}}"#.utf8)
                .write(to: brewPrefix.appendingPathComponent("Cellar/kit/0.67.0/INSTALL_RECEIPT.json"))
        }
        let kit = brewPrefix.appendingPathComponent("bin/kit")
        try FileManager.default.createDirectory(at: kit.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: kit, withDestinationURL: cellar)
        let log = root.appendingPathComponent("brew.log")
        let brew = brewPrefix.appendingPathComponent("bin/brew")
        let body = brewFails
            ? "echo \"$@\" > \"$FAKE_BREW_LOG\"\necho 'Error: Permission denied @ apply2files - \(kit.path)' >&2\nexit 1\n"
            : "echo \"$@\" > \"$FAKE_BREW_LOG\"\necho 'Uninstalling \(brewPrefix.path)/Cellar/kit/0.67.0... (5 files, 41.2MB)'\nrm -f '\(kit.path)'\n"
        try Self.executable(brew, "#!/bin/sh\n" + body)
        return (kit, brew, log)
    }

    /// A login shell's environment with `path` as its `PATH`.
    func environment(_ path: [URL]) -> [String: String] {
        ["PATH": (path.map(\.path) + ["/usr/bin", "/bin"]).joined(separator: ":"), "HOME": userHome.path,
         "FAKE_BREW_LOG": root.appendingPathComponent("brew.log").path]
    }

    var system: KitCommandSystem {
        let trash = trash
        var system = KitCommandSystem.live
        system.trash = { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
        return system
    }

    func installer(allowed: Bool = true) -> KitCommandInstaller {
        KitCommandInstaller(allowed: allowed, places: places, system: system)
    }

    func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
}

struct SetUpKitPermissionTests {
    private let home = URL(fileURLWithPath: "/Users/someone/.kit")
    private func server(version: String = "0.69.0", channel: String? = nil, home: URL? = nil) -> IncludedKitServer {
        IncludedKitServer(executable: URL(fileURLWithPath: "/Applications/Kit.app/Contents/Helpers/Server.kit/Contents/MacOS/kit"),
                          version: version, channel: channel, home: home ?? self.home)
    }

    @Test func onlyAReleaseOfKitForMacServingTheDefaultHomeMayChangeTheKitCommand() {
        #expect(SetUpKitPermission.allows(server(), bundleIdentifier: "com.akonwi.kit", defaultHome: home))
        #expect(!SetUpKitPermission.allows(server(), bundleIdentifier: "com.akonwi.kit.dev", defaultHome: home))
        #expect(!SetUpKitPermission.allows(server(version: "dev"), bundleIdentifier: "com.akonwi.kit", defaultHome: home))
        #expect(!SetUpKitPermission.allows(server(channel: "kitserver"), bundleIdentifier: "com.akonwi.kit", defaultHome: home))
        #expect(!SetUpKitPermission.allows(server(home: URL(fileURLWithPath: "/tmp/other-home")),
                                           bundleIdentifier: "com.akonwi.kit", defaultHome: home))
        #expect(!SetUpKitPermission.allows(nil, bundleIdentifier: "com.akonwi.kit", defaultHome: home))
    }
}

struct KitCommandFindingTests {
    @Test func theShellsKitIsKitsWhenItLeadsIntoTheHomesServerOrKitForMac() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        try FileManager.default.createDirectory(at: mac.places.localBin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: mac.places.link, withDestinationURL: mac.places.target)

        let report = LoginShellReport(environment: mac.environment([mac.places.localBin]), places: mac.places)

        #expect(report.command == .kits(mac.places.link))
        #expect(KitCommand.classify(mac.places.includedBundle.appendingPathComponent("Contents/MacOS/kit"),
                                    places: mac.places) == .kits(mac.places.includedBundle.appendingPathComponent("Contents/MacOS/kit")))
    }

    @Test func homebrewsFormulaIsFoundThroughItsCellarWithTheBrewBesideIt() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let formula = try mac.installFormula()

        let report = LoginShellReport(environment: mac.environment([mac.brewPrefix.appendingPathComponent("bin")]),
                                      places: mac.places)

        #expect(report.command == .homebrew(formula.kit, brew: formula.brew))
    }

    @Test func aCellarKitWithoutKitsTapsReceiptIsAnotherFile() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let unreceipted = try mac.installFormula(tap: nil)
        #expect(KitCommand.classify(unreceipted.kit, places: mac.places) == .other(unreceipted.kit))

        try Data(#"{"source":{"tap":"someone/else"}}"#.utf8)
            .write(to: mac.brewPrefix.appendingPathComponent("Cellar/kit/0.67.0/INSTALL_RECEIPT.json"))
        #expect(KitCommand.classify(unreceipted.kit, places: mac.places) == .other(unreceipted.kit))
    }

    @Test func theFirstKitOnThePathWinsAndNoneIsFoundWithoutOne() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let other = mac.root.appendingPathComponent("usr-local/bin/kit")
        try FakeMac.executable(other, "#!/bin/sh\n")
        _ = try mac.installFormula()

        let first = LoginShellReport(environment: mac.environment([other.deletingLastPathComponent(),
                                                                  mac.brewPrefix.appendingPathComponent("bin")]),
                                     places: mac.places)
        let none = LoginShellReport(environment: mac.environment([mac.places.localBin]), places: mac.places)

        #expect(first.command == .other(other))
        #expect(none.command == .none)
    }

    @Test func aLoginShellsEnvironmentIsReadFromTheFileItWrites() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        // A stand-in shell that prints noise, then runs the command it is given.
        let shell = mac.root.appendingPathComponent("fake-shell")
        try FakeMac.executable(shell, "#!/bin/sh\necho 'rc noise'\nPATH=/fake/bin:/usr/bin; export PATH\neval \"$4\"\n")

        let environment = try await LoginShell(shell: shell, directory: mac.userHome, environment: ["HOME": mac.userHome.path]).read()

        #expect(environment["PATH"] == "/fake/bin:/usr/bin")
        #expect(environment["HOME"] == mac.userHome.path)
    }
}

extension KitCommandFindingTests {
    @Test func aProcessAnRcFileLeavesRunningDoesntHoldUpTheCheck() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let shell = mac.root.appendingPathComponent("fake-shell")
        try FakeMac.executable(shell, "#!/bin/sh\n(sleep 4) &\nPATH=/fake/bin; export PATH\neval \"$4\"\n")
        let started = Date()

        let environment = try await LoginShell(shell: shell, directory: mac.userHome, environment: [:], timeout: 10).read()

        #expect(environment["PATH"] == "/fake/bin")
        #expect(Date().timeIntervalSince(started) < 3)
    }

    @Test func aShellThatFailsSaysHowWithTheLastLineItPrinted() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let shell = mac.root.appendingPathComponent("zsh")
        try FakeMac.executable(shell, "#!/bin/sh\necho 'zsh: no such file: ~/.zshrc.local' >&2\nexit 1\n")

        await #expect(throws: KitServerCommandError(message: "zsh exited with status 1: zsh: no such file: ~/.zshrc.local")) {
            try await LoginShell(shell: shell, directory: mac.userHome, environment: [:]).read()
        }
    }
}

struct KitCommandPlanTests {
    private let zsh = URL(fileURLWithPath: "/bin/zsh")

    @Test func switchingFromHomebrewUninstallsLinksAndAddsThePathLineToZprofile() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let formula = try mac.installFormula()
        let report = LoginShellReport(environment: mac.environment([mac.brewPrefix.appendingPathComponent("bin")]),
                                      places: mac.places)

        let plan = try #require(KitCommandPlan.make(for: report, places: mac.places, shell: zsh))

        #expect(plan.steps == [.uninstallFormula(brew: formula.brew), .link(mac.places.link),
                               .addPath(profile: mac.userHome.appendingPathComponent(".zprofile"))])
        #expect(plan.actionTitle == "Switch to Kit’s kit…")
        #expect(plan.confirmationTitle == "Switch to Kit’s kit?")
        #expect(plan.confirmationButton == "Switch")
        #expect(plan.confirmationMessage(mac.places)
            == "Kit uninstalls Homebrew’s formula, links Kit for Mac’s kit in your shell, and adds one line to ~/.zprofile.")
        #expect(plan.confirmationLines(mac.places) == [
            "brew uninstall akonwi/tap/kit",
            "~/.local/bin/kit → ~/.kit/server/Current/…/kit",
            #"export PATH="$HOME/.local/bin:$PATH" # Added by Kit"#,
        ])
    }

    @Test func anotherKitInAWritableFolderIsReplacedInPlace() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let other = mac.root.appendingPathComponent("usr-local/bin/kit")
        try FakeMac.executable(other, "#!/bin/sh\n")
        let report = LoginShellReport(environment: mac.environment([other.deletingLastPathComponent()]), places: mac.places)

        let plan = try #require(KitCommandPlan.make(for: report, places: mac.places, shell: zsh))

        #expect(plan.steps == [.replace(other, try #require(FileIdentity(other)))])
        #expect(plan.confirmationMessage(mac.places) == "Kit moves this kit to the Trash and links Kit for Mac’s kit in its place.")
        #expect(plan.confirmationLines(mac.places) == ["\(other.path) → Trash", "\(other.path) → ~/.kit/server/Current/…/kit"])
    }

    @Test func anotherKitInAFolderKitCantWriteOffersTheLocalBinLinkInstead() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let other = mac.root.appendingPathComponent("usr-local/bin/kit")
        try FakeMac.executable(other, "#!/bin/sh\n")
        let report = LoginShellReport(environment: mac.environment([other.deletingLastPathComponent(), mac.places.localBin]),
                                      places: mac.places)

        let plan = try #require(KitCommandPlan.make(for: report, places: mac.places, shell: zsh, writable: { _ in false }))

        #expect(plan.kind == .install)
        #expect(plan.blocked == other)
        #expect(plan.steps == [.link(mac.places.link)])
        #expect(plan.confirmationMessage(mac.places) == "Kit links Kit for Mac’s kit in your shell.")
    }

    @Test func installingWithNoKitAddsThePathLineOnlyWhenLocalBinIsOffThePath() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let off = LoginShellReport(environment: mac.environment([]), places: mac.places)
        let on = LoginShellReport(environment: mac.environment([mac.places.localBin]), places: mac.places)

        let adding = try #require(KitCommandPlan.make(for: off, places: mac.places, shell: zsh))
        let linking = try #require(KitCommandPlan.make(for: on, places: mac.places, shell: zsh))

        #expect(adding.steps == [.link(mac.places.link), .addPath(profile: mac.userHome.appendingPathComponent(".zprofile"))])
        #expect(adding.confirmationMessage(mac.places) == "Kit links Kit for Mac’s kit in your shell and adds one line to ~/.zprofile.")
        #expect(adding.confirmationLines(mac.places) == ["~/.local/bin/kit → ~/.kit/server/Current/…/kit",
                                                         #"export PATH="$HOME/.local/bin:$PATH" # Added by Kit"#])
        #expect(linking.steps == [.link(mac.places.link)])
    }

    @Test func theProfileIsTheOneTheLoginShellReads() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let zsh = KitCommandPlan.profile(shell: URL(fileURLWithPath: "/bin/zsh"), environment: ["ZDOTDIR": "/Users/someone/.config/zsh"],
                                         userHome: home, exists: { _ in false })
        let bashWithProfile = KitCommandPlan.profile(shell: URL(fileURLWithPath: "/bin/bash"), environment: [:], userHome: home,
                                                     exists: { $0.lastPathComponent == ".profile" })
        let bash = KitCommandPlan.profile(shell: URL(fileURLWithPath: "/opt/homebrew/bin/bash"), environment: [:], userHome: home,
                                          exists: { _ in false })
        let fish = KitCommandPlan.profile(shell: URL(fileURLWithPath: "/opt/homebrew/bin/fish"), environment: [:], userHome: home)

        #expect(zsh?.path == "/Users/someone/.config/zsh/.zprofile")
        #expect(bashWithProfile?.path == "/Users/someone/.profile")
        #expect(bash?.path == "/Users/someone/.bash_profile")
        #expect(fish == nil)
    }

    @Test func aShellWithoutAKnownProfileAsksTheUserToAddLocalBin() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let report = LoginShellReport(environment: mac.environment([]), places: mac.places)

        let plan = try #require(KitCommandPlan.make(for: report, places: mac.places, shell: URL(fileURLWithPath: "/opt/homebrew/bin/fish")))

        #expect(plan.steps == [.link(mac.places.link)])
        #expect(plan.confirmationMessage(mac.places)
            == "Kit links Kit for Mac’s kit in your shell. Then add ~/.local/bin to your shell’s PATH.")
    }
}

struct KitCommandInstallerTests {
    private let line = #"export PATH="$HOME/.local/bin:$PATH" # Added by Kit"#

    @Test func switchingFromHomebrewRunsBrewWithTheLoginEnvironmentThenLinksAndAddsTheLine() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let formula = try mac.installFormula()
        let profile = mac.userHome.appendingPathComponent(".zprofile")
        try Data("eval \"$(/opt/homebrew/bin/brew shellenv)\"\n".utf8).write(to: profile)
        let report = LoginShellReport(environment: mac.environment([mac.brewPrefix.appendingPathComponent("bin")]),
                                      places: mac.places)
        let plan = try #require(KitCommandPlan.make(for: report, places: mac.places, shell: URL(fileURLWithPath: "/bin/zsh")))

        try await mac.installer().run(plan, environment: report.environment)

        #expect(mac.read(formula.log) == "uninstall akonwi/tap/kit\n")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: mac.places.link.path) == mac.places.target.path)
        #expect(mac.read(profile) == "eval \"$(/opt/homebrew/bin/brew shellenv)\"\n\(line)\n")
        let after = LoginShellReport(environment: mac.environment([mac.places.localBin, mac.brewPrefix.appendingPathComponent("bin")]),
                                     places: mac.places)
        #expect(after.command == .kits(mac.places.link))
    }

    @Test func aFailedBrewStopsBeforeAnythingElseChangesAndKeepsItsLastLines() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let formula = try mac.installFormula(brewFails: true)
        let report = LoginShellReport(environment: mac.environment([mac.brewPrefix.appendingPathComponent("bin")]),
                                      places: mac.places)
        let plan = try #require(KitCommandPlan.make(for: report, places: mac.places, shell: URL(fileURLWithPath: "/bin/zsh")))

        await #expect(throws: KitCommandError.brewFailed(output: "Error: Permission denied @ apply2files - \(formula.kit.path)")) {
            try await mac.installer().run(plan, environment: report.environment)
        }

        #expect(!FileManager.default.fileExists(atPath: mac.places.link.path))
        #expect(!FileManager.default.fileExists(atPath: mac.userHome.appendingPathComponent(".zprofile").path))
    }

    @Test func replacingAnotherKitMovesItToTheTrashAndLinksKitsInItsPlace() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let other = mac.root.appendingPathComponent("usr-local/bin/kit")
        try FakeMac.executable(other, "#!/bin/sh\necho tarball\n")

        try mac.installer().replace(other, identity: try #require(FileIdentity(other)))

        #expect(mac.read(mac.trash.appendingPathComponent("kit")) == "#!/bin/sh\necho tarball\n")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: other.path) == mac.places.target.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.deletingLastPathComponent().path) == ["kit"])
    }

    @Test func aKitThatChangedSinceTheUserConfirmedIsLeftAlone() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let other = mac.root.appendingPathComponent("usr-local/bin/kit")
        try FakeMac.executable(other, "#!/bin/sh\necho tarball\n")
        let confirmed = try #require(FileIdentity(other))
        try FileManager.default.removeItem(at: other)
        try FakeMac.executable(other, "#!/bin/sh\necho newer\n")

        #expect(throws: KitCommandError.failed("\(other.path) changed since you confirmed. Check again.")) {
            try mac.installer().replace(other, identity: confirmed)
        }

        #expect(mac.read(other) == "#!/bin/sh\necho newer\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.trash.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.deletingLastPathComponent().path) == ["kit"])
    }

    @Test func aKitTheTrashRefusesGoesBackWhereItWas() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let other = mac.root.appendingPathComponent("usr-local/bin/kit")
        try FakeMac.executable(other, "#!/bin/sh\necho tarball\n")
        var system = mac.system
        system.trash = { _ in throw CocoaError(.fileWriteNoPermission) }
        let installer = KitCommandInstaller(allowed: true, places: mac.places, system: system)

        #expect(throws: KitCommandError.self) { try installer.replace(other, identity: try #require(FileIdentity(other))) }

        #expect(mac.read(other) == "#!/bin/sh\necho tarball\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.deletingLastPathComponent().path) == ["kit"])
    }

    @Test func theLinkReplacesOnlyALinkKitMade() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let manager = FileManager.default
        try manager.createDirectory(at: mac.places.localBin, withIntermediateDirectories: true)
        // A link to a version since removed is still Kit's.
        try manager.createSymbolicLink(atPath: mac.places.link.path,
                                       withDestinationPath: mac.kitHome.appendingPathComponent("server/Versions/0.68.0/Kit Server.app/Contents/MacOS/kit").path)

        try mac.installer().link(mac.places.link)
        #expect(try manager.destinationOfSymbolicLink(atPath: mac.places.link.path) == mac.places.target.path)

        try manager.removeItem(at: mac.places.link)
        try Data("mine".utf8).write(to: mac.places.link)
        #expect(throws: KitCommandError.linkExists("~/.local/bin/kit")) { try mac.installer().link(mac.places.link) }
        #expect(mac.read(mac.places.link) == "mine")
    }

    @Test func thePathLineIsAppendedOnceKeepingTheFilesEndingAndPermissions() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let profile = mac.userHome.appendingPathComponent(".zprofile")
        try Data("export A=1".utf8).write(to: profile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profile.path)

        try mac.installer().addPath(to: profile)
        try mac.installer().addPath(to: profile)

        #expect(mac.read(profile) == "export A=1\n\(line)\n")
        #expect(try FileManager.default.attributesOfItem(atPath: profile.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func thePathLineKeepsWindowsLineEndingsAndAnEmptyFileGetsOnlyTheLine() {
        #expect(KitCommandInstaller.appendingPathLine(to: Data("a\r\nb\r\n".utf8)) == Data("a\r\nb\r\n\(line)\r\n".utf8))
        #expect(KitCommandInstaller.appendingPathLine(to: Data()) == Data("\(line)\n".utf8))
        // The last line's ending wins in a file that mixes them.
        #expect(KitCommandInstaller.appendingPathLine(to: Data("a\r\nb\nc".utf8)) == Data("a\r\nb\nc\n\(line)\n".utf8))
        #expect(KitCommandInstaller.appendingPathLine(to: Data("a\nb\r\nc".utf8)) == Data("a\nb\r\nc\r\n\(line)\r\n".utf8))
        #expect(KitCommandInstaller.appendingPathLine(to: Data("x\n  \(line)\n".utf8)) == nil)
    }

    @Test func aProfileThatIsALinkIsChangedWhereItLeads() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let dotfile = mac.root.appendingPathComponent("dotfiles/zprofile")
        try FileManager.default.createDirectory(at: dotfile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("export A=1\n".utf8).write(to: dotfile)
        let profile = mac.userHome.appendingPathComponent(".zprofile")
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: dotfile)

        try mac.installer().addPath(to: profile)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: profile.path) == dotfile.path)
        #expect(mac.read(dotfile) == "export A=1\n\(line)\n")
    }

    @Test func aBuildThatMayNotChangeTheKitCommandChangesNothing() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let formula = try mac.installFormula()
        let other = mac.root.appendingPathComponent("usr-local/bin/kit")
        try FakeMac.executable(other, "#!/bin/sh\n")
        let profile = mac.userHome.appendingPathComponent(".zprofile")
        let installer = mac.installer(allowed: false)
        let report = LoginShellReport(environment: mac.environment([mac.brewPrefix.appendingPathComponent("bin")]),
                                      places: mac.places)
        let plan = try #require(KitCommandPlan.make(for: report, places: mac.places, shell: URL(fileURLWithPath: "/bin/zsh")))

        await #expect(throws: KitCommandError.notAllowed) { try await installer.run(plan, environment: report.environment) }
        await #expect(throws: KitCommandError.notAllowed) {
            try await installer.uninstallFormula(formula.brew, environment: report.environment, printed: { _ in })
        }
        #expect(throws: KitCommandError.notAllowed) { try installer.link(mac.places.link) }
        #expect(throws: KitCommandError.notAllowed) { try installer.replace(other, identity: try #require(FileIdentity(other))) }
        #expect(throws: KitCommandError.notAllowed) { try installer.addPath(to: profile) }

        #expect(!FileManager.default.fileExists(atPath: formula.log.path))
        #expect(FileManager.default.fileExists(atPath: formula.kit.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.trash.path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: mac.places.localBin.path))
        #expect(!FileManager.default.fileExists(atPath: profile.path))
    }
}

/// A server Kit for Mac runs, so only the command line is open.
private struct InstalledKitServer: KitServerCommands {
    func status() async throws -> KitServerStatus? {
        KitServerStatus(kitVersion: "0.69.0", protocolVersion: 52, activity: .init(working: 0, waiting: 0), pid: 1)
    }
    func start() async throws {}
    func restart(_ request: KitServerRestart) async -> KitServerRestartOutcome { .restarted }
}

/// The environments a stand-in login shell prints, one per read.
private final class ScriptedShell: @unchecked Sendable {
    private let lock = NSLock()
    private var environments: [[String: String]]
    private(set) var reads = 0

    init(_ environments: [[String: String]]) { self.environments = environments }

    func read() -> [String: String] {
        lock.withLock {
            reads += 1
            return environments.count > 1 ? environments.removeFirst() : environments[0]
        }
    }
}

@MainActor
struct SetUpKitCommandLineFlowTests {
    @Test func installingTheKitCommandChecksAgainInANewLoginShell() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let defaults = UserDefaults(suiteName: "SetUpKitCommandLineFlowTests-\(UUID().uuidString)")!
        let included = IncludedKitServer(executable: mac.places.includedBundle.appendingPathComponent("Contents/MacOS/kit"),
                                         version: "0.69.0", channel: nil, home: mac.kitHome)
        let server = KitServerModel(included: included, commands: InstalledKitServer(), defaults: defaults,
                                    idleCheckInterval: .seconds(3600))
        await server.refresh()
        // Before: no kit, and ~/.local/bin isn't on PATH. After: the profile
        // line puts it there.
        let shell = ScriptedShell([mac.environment([]), mac.environment([mac.places.localBin])])
        let model = SetUpKitModel(server: server, allowed: true, userHome: mac.userHome, shell: URL(fileURLWithPath: "/bin/zsh"),
                                  readShell: { shell.read() }, system: mac.system, defaults: defaults)
        await model.check()
        let plan = try #require(model.plan)

        await model.perform(plan)

        #expect(shell.reads == 2)
        #expect(model.commandItem?.mark == .done)
        #expect(model.commandItem?.detail == "kit is Kit for Mac’s, checked in a new login shell")
        #expect(model.commandItem?.path == "~/.local/bin/kit")
        #expect(!model.open)
        #expect(mac.read(mac.userHome.appendingPathComponent(".zprofile"))
            == #"export PATH="$HOME/.local/bin:$PATH" # Added by Kit"# + "\n")
    }

    @Test func aFailedStepShowsWhyAndChecksAgainWhenAsked() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        try FileManager.default.createDirectory(at: mac.places.localBin, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: mac.places.link)
        let defaults = UserDefaults(suiteName: "SetUpKitCommandLineFlowTests-\(UUID().uuidString)")!
        let included = IncludedKitServer(executable: mac.places.includedBundle.appendingPathComponent("Contents/MacOS/kit"),
                                         version: "0.69.0", channel: nil, home: mac.kitHome)
        let server = KitServerModel(included: included, commands: InstalledKitServer(), defaults: defaults,
                                    idleCheckInterval: .seconds(3600))
        // ~/.local/bin is on PATH but its kit isn't executable, so no kit is found.
        let shell = ScriptedShell([mac.environment([mac.places.localBin])])
        let model = SetUpKitModel(server: server, allowed: true, userHome: mac.userHome, shell: URL(fileURLWithPath: "/bin/zsh"),
                                  readShell: { shell.read() }, system: mac.system, defaults: defaults)
        await model.check()

        await model.perform(try #require(model.plan))

        #expect(model.commandItem?.mark == .failed)
        #expect(model.commandItem?.title == "Kit couldn’t install the kit command")
        #expect(model.commandItem?.detail == "~/.local/bin/kit already exists. Move it to the Trash, then check again.")
        #expect(model.commandItem?.actions == [.checkAgain])
        #expect(mac.read(mac.places.link) == "mine")
    }
}

/// Renames that let a test change files just before a given call, or fail
/// it, as another process or a full disk might.
private final class InterferingRenames: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let before: [Int: () -> Void]
    private let failing: Set<Int>

    init(before: [Int: () -> Void] = [:], failing: Set<Int> = []) {
        (self.before, self.failing) = (before, failing)
    }

    func rename(_ from: URL, _ to: URL, _ flags: Int32) -> Bool {
        let call = lock.withLock { calls += 1; return calls }
        before[call]?()
        if failing.contains(call) { errno = EIO; return false }
        return renamex_np(from.path, to.path, UInt32(flags)) == 0
    }
}

struct KitCommandRollbackTests {
    private func installer(_ mac: FakeMac, _ renames: InterferingRenames,
                           trash: (@Sendable (URL) throws -> Void)? = nil) -> KitCommandInstaller {
        var system = mac.system
        system.rename = { renames.rename($0, $1, $2) }
        if let trash { system.trash = trash }
        return KitCommandInstaller(allowed: true, places: mac.places, system: system)
    }

    private func entries(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    /// `~/.local/bin/kit` as an old Kit link, which a link replaces.
    private func oldLink(_ mac: FakeMac) throws {
        try FileManager.default.createDirectory(at: mac.places.localBin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: mac.places.link.path,
            withDestinationPath: mac.kitHome.appendingPathComponent("server/Versions/0.68.0/Kit Server.app/Contents/MacOS/kit").path)
    }

    private func overwrite(_ url: URL, _ text: String) {
        try? FileManager.default.removeItem(at: url)
        try? Data(text.utf8).write(to: url)
    }

    @Test func aLinkThatChangedBeforeTheSwapGoesBackAndKitsIsRemoved() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        try oldLink(mac)
        let link = mac.places.link
        let renames = InterferingRenames(before: [1: { self.overwrite(link, "mine") }])

        #expect(throws: KitCommandError.failed("~/.local/bin/kit changed while Kit was linking it. Nothing changed. Check again.")) {
            try installer(mac, renames).link(link)
        }

        #expect(mac.read(link) == "mine")
        #expect(try entries(mac.places.localBin) == ["kit"])
    }

    @Test func aSwapBackThatFailsKeepsWhatKitMovedAndSaysWhere() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        try oldLink(mac)
        let link = mac.places.link
        let renames = InterferingRenames(before: [1: { self.overwrite(link, "mine") }], failing: [2])

        do {
            try installer(mac, renames).link(link)
            Issue.record("the link should have failed")
        } catch {
            #expect(error.localizedDescription.hasPrefix("~/.local/bin/kit changed while Kit was linking it. Kit couldn’t put it back, so it is in ~/.local/bin/.kit-link-"))
        }

        let kept = try entries(mac.places.localBin).filter { $0.hasPrefix(".kit-link-") }
        #expect(kept.count == 1)
        #expect(mac.read(mac.places.localBin.appendingPathComponent(kept[0])) == "mine")
    }

    @Test func aFileThatAppearsDuringTheSwapBackIsKept() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        try oldLink(mac)
        let link = mac.places.link
        // The user's file comes out of the first swap; another replaces
        // Kit's link before the swap back.
        let renames = InterferingRenames(before: [1: { self.overwrite(link, "mine") }, 2: { self.overwrite(link, "newer") }])

        #expect(throws: KitCommandError.self) { try installer(mac, renames).link(link) }

        #expect(mac.read(link) == "mine")
        let kept = try entries(mac.places.localBin).filter { $0.hasPrefix(".kit-link-") }
        #expect(kept.count == 1)
        #expect(mac.read(mac.places.localBin.appendingPathComponent(kept[0])) == "newer")
    }

    @Test func aKitTheTrashRefusesThatCantGoBackStaysInTheHoldingFolder() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let other = mac.root.appendingPathComponent("usr-local/bin/kit")
        try FakeMac.executable(other, "#!/bin/sh\necho tarball\n")
        // 1 swaps in the link, 2 moves the file to its own name, 3 would put it back.
        let renames = InterferingRenames(failing: [3])

        #expect(throws: KitCommandError.self) {
            try installer(mac, renames, trash: { _ in throw CocoaError(.fileWriteNoPermission) })
                .replace(other, identity: try #require(FileIdentity(other)))
        }

        let holding = try entries(other.deletingLastPathComponent()).filter { $0.hasPrefix(".kit-replace-") }
        #expect(holding.count == 1)
        #expect(mac.read(other.deletingLastPathComponent().appendingPathComponent(holding[0]).appendingPathComponent("kit"))
            == "#!/bin/sh\necho tarball\n")
    }

    @Test func aProfileEditedDuringTheWriteKeepsTheEdit() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let profile = mac.userHome.appendingPathComponent(".zprofile")
        try Data("export A=1\n".utf8).write(to: profile)
        let renames = InterferingRenames(before: [1: { try? Data("export A=2\n".utf8).write(to: profile) }])

        #expect(throws: KitCommandError.failed("~/.zprofile changed while Kit was editing it. Nothing changed. Check again.")) {
            try installer(mac, renames).addPath(to: profile)
        }

        #expect(mac.read(profile) == "export A=2\n")
        #expect(try entries(mac.userHome) == [".kit", ".zprofile"])
    }
}

struct SetUpKitCommandItemTests {
    @Test func homebrewsKitSaysTerminalsRunItUntilTheSwitch() throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let formula = try mac.installFormula()
        let report = LoginShellReport(environment: mac.environment([mac.brewPrefix.appendingPathComponent("bin")]),
                                      places: mac.places)
        let plan = KitCommandPlan.make(for: report, places: mac.places, shell: URL(fileURLWithPath: "/bin/zsh"))

        let item = SetUpKitCommandItem(.checked(report), places: mac.places, plan: plan)

        #expect(item.mark == .open)
        #expect(item.detail == "kit is Homebrew’s formula")
        #expect(item.path == formula.kit.path)
        #expect(item.note == "Terminals, including Kit’s, run this kit, which can fall behind Kit Server after an update.")
        #expect(item.actions == [.perform("Switch to Kit’s kit…")])
    }
}
