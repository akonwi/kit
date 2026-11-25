import Darwin
import Foundation

/// Whether this app may change the user's `kit` command, shell profile,
/// Homebrew installation, or Trash (ADR 0076). Only a release of Kit for Mac
/// serving the default Kit home may; Kit Dev and channel builds never do.
enum SetUpKitPermission {
    /// The release app's bundle identifier.
    static let releaseIdentifier = "com.akonwi.kit"

    static func allows(_ server: IncludedKitServer?, bundleIdentifier: String = AppIdentity.bundleIdentifier,
                       defaultHome: URL = DevHomeResolver.defaultHome) -> Bool {
        guard let server, bundleIdentifier == releaseIdentifier, server.channel == nil,
              ReleaseVersion(server.version) != nil else { return false }
        return IncludedKitServer.sameDirectory(server.home, defaultHome)
    }
}

/// Where the `kit` command is installed, and where Kit for Mac's links lead.
struct KitCommandPlaces: Equatable, Sendable {
    /// The user's home directory, which holds `.local/bin` and shell profiles.
    let userHome: URL
    /// The Kit home whose server `kit` runs.
    let home: URL
    /// The Kit Server inside Kit for Mac.
    let includedBundle: URL

    init(userHome: URL, home: URL, includedBundle: URL) {
        (self.userHome, self.home, self.includedBundle) = (userHome, home, includedBundle)
    }

    init(userHome: URL, server: IncludedKitServer) {
        // The executable is Server.kit/Contents/MacOS/kit.
        let bundle = server.executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        self.init(userHome: userHome, home: server.home, includedBundle: bundle)
    }

    var localBin: URL { userHome.appendingPathComponent(".local/bin", isDirectory: true) }
    /// The link Install kit Command makes.
    var link: URL { localBin.appendingPathComponent("kit") }
    /// The installed versions of the home's server.
    var server: URL { home.appendingPathComponent("server", isDirectory: true) }
    /// The current version's `kit`, which every Kit link leads to, so it
    /// never changes when Kit for Mac updates.
    var target: URL { server.appendingPathComponent("Current/Kit Server.app/Contents/MacOS/kit") }

    /// `url`'s path with the user's home written as `~`.
    func abbreviated(_ url: URL) -> String {
        let path = url.standardizedFileURL.path, home = userHome.standardizedFileURL.path
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// The link's destination as the confirmation shows it.
    var shortTarget: String { abbreviated(server.appendingPathComponent("Current")) + "/…/kit" }

    /// Whether `url` is Kit's own `kit`: in the home's server or Kit for
    /// Mac's, or a link that leads there.
    func isKits(_ url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath()
        return isInside(resolved, server) || isInside(resolved, includedBundle)
    }
}

/// The `kit` a login shell finds on its `PATH`.
enum KitCommand: Equatable, Sendable {
    /// Kit for Mac's.
    case kits(URL)
    /// Homebrew's formula, which `brew` uninstalls.
    case homebrew(URL, brew: URL)
    /// Another file, such as a release tarball's executable.
    case other(URL)
    case none

    /// The first executable `kit` in `path`'s directories.
    static func find(in path: [String], places: KitCommandPlaces) -> KitCommand {
        for directory in path where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("kit")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), !isDirectory.boolValue,
               FileManager.default.isExecutableFile(atPath: candidate.path) {
                return classify(candidate, places: places)
            }
        }
        return .none
    }

    static func classify(_ url: URL, places: KitCommandPlaces) -> KitCommand {
        if places.isKits(url) { return .kits(url) }
        if let brew = formulaBrew(url) { return .homebrew(url, brew: brew) }
        return .other(url)
    }

    /// The `brew` that installed `url` from Kit's tap: `url` leads into a
    /// `Cellar/kit/<version>` keg whose install receipt names the tap, with
    /// an executable `bin/brew` beside the Cellar. Anything else is nil.
    private static func formulaBrew(_ url: URL) -> URL? {
        let components = url.resolvingSymlinksInPath().pathComponents
        guard let cellar = components.indices.first(where: { $0 + 2 < components.count && components[$0] == "Cellar"
                                                                 && components[$0 + 1] == "kit" }) else { return nil }
        let prefix = URL(fileURLWithPath: NSString.path(withComponents: Array(components[..<cellar])), isDirectory: true)
        let keg = URL(fileURLWithPath: NSString.path(withComponents: Array(components[...(cellar + 2)])), isDirectory: true)
        let brew = prefix.appendingPathComponent("bin/brew")
        guard FileManager.default.isExecutableFile(atPath: brew.path),
              let data = try? Data(contentsOf: keg.appendingPathComponent("INSTALL_RECEIPT.json")),
              let receipt = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let source = receipt["source"] as? [String: Any],
              source["tap"] as? String == KitCommandPlan.tap else { return nil }
        return brew
    }

    var path: URL? {
        switch self {
        case .kits(let url), .homebrew(let url, _), .other(let url): url
        case .none: nil
        }
    }
}

/// What a new login shell reported: its environment, and the `kit` it finds.
struct LoginShellReport: Equatable, Sendable {
    let environment: [String: String]
    let command: KitCommand

    init(environment: [String: String], places: KitCommandPlaces) {
        self.environment = environment
        command = KitCommand.find(in: Self.path(environment), places: places)
    }

    static func path(_ environment: [String: String]) -> [String] {
        (environment["PATH"] ?? "").split(separator: ":").map(String.init)
    }

    /// Whether `directory` is on the shell's `PATH`.
    func hasOnPath(_ directory: URL) -> Bool {
        let wanted = directory.standardizedFileURL.path
        return Self.path(environment).contains { URL(fileURLWithPath: $0).standardizedFileURL.path == wanted }
    }
}

/// What one of the checklist's command line actions does, which its
/// confirmation lists before anything changes.
struct KitCommandPlan: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Uninstalls Homebrew's formula, then links Kit's.
        case switchFromHomebrew
        /// Moves another file to the Trash and links Kit's in its place.
        case replace
        /// Links `~/.local/bin/kit`.
        case install
    }

    enum Step: Equatable, Sendable {
        /// `brew uninstall akonwi/tap/kit`.
        case uninstallFormula(brew: URL)
        /// Moves the file, which must still be the one found, to the Trash
        /// and links Kit's `kit` there.
        case replace(URL, FileIdentity)
        /// Links Kit's `kit` here; the path must hold nothing, or a Kit link.
        case link(URL)
        /// Appends the `PATH` line to the profile.
        case addPath(profile: URL)
    }

    static let tap = "akonwi/tap"
    static let formula = "akonwi/tap/kit"
    static let pathLine = #"export PATH="$HOME/.local/bin:$PATH" # Added by Kit"#

    let kind: Kind
    let steps: [Step]
    /// A `kit` this plan can't replace, because its folder isn't writable.
    var blocked: URL?
    /// The shell's profile is unknown, so the user adds `~/.local/bin` to
    /// its `PATH`.
    var profileUnknown = false

    /// The plan for what `report` found, or nil when its `kit` is Kit's.
    /// `writable` tells whether a folder can be changed.
    static func make(for report: LoginShellReport, places: KitCommandPlaces, shell: URL,
                     writable: (URL) -> Bool = { FileManager.default.isWritableFile(atPath: $0.path) }) -> KitCommandPlan? {
        var pathSteps: [Step] = [.link(places.link)]
        var profileUnknown = false
        if !report.hasOnPath(places.localBin) {
            if let profile = profile(shell: shell, environment: report.environment, userHome: places.userHome) {
                pathSteps.append(.addPath(profile: profile))
            } else {
                profileUnknown = true
            }
        }
        switch report.command {
        case .kits:
            return nil
        case .homebrew(_, let brew):
            return KitCommandPlan(kind: .switchFromHomebrew, steps: [.uninstallFormula(brew: brew)] + pathSteps,
                                  profileUnknown: profileUnknown)
        case .other(let url):
            if writable(url.deletingLastPathComponent()), let identity = FileIdentity(url) {
                return KitCommandPlan(kind: .replace, steps: [.replace(url, identity)])
            }
            return KitCommandPlan(kind: .install, steps: pathSteps, blocked: url, profileUnknown: profileUnknown)
        case .none:
            return KitCommandPlan(kind: .install, steps: pathSteps, profileUnknown: profileUnknown)
        }
    }

    /// The login profile `shell` reads, or nil for a shell other than zsh
    /// or bash. Bash reads the first of its three profiles that exists, so a
    /// new `.bash_profile` would hide an existing `.profile`.
    static func profile(shell: URL, environment: [String: String], userHome: URL,
                        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL? {
        switch shell.lastPathComponent {
        case "zsh":
            let directory = environment["ZDOTDIR"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } ?? userHome
            return directory.appendingPathComponent(".zprofile")
        case "bash":
            let profiles = [".bash_profile", ".bash_login", ".profile"].map { userHome.appendingPathComponent($0) }
            return profiles.first(where: exists) ?? profiles[0]
        default:
            return nil
        }
    }

    /// The item's button.
    var actionTitle: String {
        switch kind {
        case .switchFromHomebrew: "Switch to Kit’s kit…"
        case .replace: "Use Kit’s kit…"
        case .install: "Install kit Command…"
        }
    }

    /// The item's title while the plan runs.
    var workingTitle: String {
        switch kind {
        case .switchFromHomebrew: "Switching to Kit’s kit…"
        case .replace: "Using Kit’s kit…"
        case .install: "Installing the kit command…"
        }
    }

    /// The confirmation's title and button.
    var confirmationTitle: String {
        switch kind {
        case .switchFromHomebrew: "Switch to Kit’s kit?"
        case .replace: "Use Kit’s kit?"
        case .install: "Install kit Command?"
        }
    }

    var confirmationButton: String {
        switch kind {
        case .switchFromHomebrew: "Switch"
        case .replace: "Use Kit’s kit"
        case .install: "Install"
        }
    }

    /// What the confirmation says the plan does.
    func confirmationMessage(_ places: KitCommandPlaces) -> String {
        let profile = steps.lazy.compactMap { step -> URL? in
            if case .addPath(let profile) = step { return profile }
            return nil
        }.first.map(places.abbreviated)
        let addsLine = profile.map { ", and adds one line to \($0)" } ?? ""
        var message = switch kind {
        case .switchFromHomebrew: "Kit uninstalls Homebrew’s formula, links Kit for Mac’s kit in your shell\(addsLine)."
        case .replace: "Kit moves this kit to the Trash and links Kit for Mac’s kit in its place."
        case .install: profile.map { "Kit links Kit for Mac’s kit in your shell and adds one line to \($0)." }
            ?? "Kit links Kit for Mac’s kit in your shell."
        }
        if profileUnknown { message += " Then add ~/.local/bin to your shell’s PATH." }
        return message
    }

    /// The commands, links, and profile line the plan makes, one per line.
    func confirmationLines(_ places: KitCommandPlaces) -> [String] {
        steps.flatMap { step -> [String] in
            switch step {
            case .uninstallFormula: ["brew uninstall \(Self.formula)"]
            case .replace(let url, _): ["\(places.abbreviated(url)) → Trash", "\(places.abbreviated(url)) → \(places.shortTarget)"]
            case .link(let url): ["\(places.abbreviated(url)) → \(places.shortTarget)"]
            case .addPath: [Self.pathLine]
            }
        }
    }
}

/// Which file a path names, without following a link there, so Kit can
/// tell whether it is still the file it checked.
struct FileIdentity: Equatable, Sendable {
    let device: Int64
    let inode: UInt64

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        (device, inode) = (Int64(info.st_dev), UInt64(info.st_ino))
    }
}

/// Why a command line action stopped.
enum KitCommandError: Error, Equatable, LocalizedError {
    /// This build never changes the user's `kit` (`SetUpKitPermission`).
    case notAllowed
    /// `brew` failed; nothing else changed.
    case brewFailed(output: String)
    /// A file Kit didn't make is where its link goes.
    case linkExists(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notAllowed: "This build of Kit doesn’t change the kit command."
        case .brewFailed(let output): output
        case .linkExists(let path): "\(path) already exists. Move it to the Trash, then check again."
        case .failed(let message): message
        }
    }
}

/// What the actions do outside Kit's own files, so tests can stand in a
/// fake `brew` and Trash.
struct KitCommandSystem: Sendable {
    /// Runs `brew` with its arguments and the login shell's environment,
    /// passing on what it prints, and returns its status and output.
    var brew: @Sendable (_ brew: URL, _ arguments: [String], _ environment: [String: String],
                         _ printed: @escaping @Sendable (String) -> Void) async throws -> (status: Int32, output: String)
    /// Moves a file to the Trash.
    var trash: @Sendable (URL) throws -> Void
    /// `renamex_np` with its flags; true when it succeeded.
    var rename: @Sendable (_ from: URL, _ to: URL, _ flags: Int32) -> Bool = { from, to, flags in
        renamex_np(from.path, to.path, UInt32(flags)) == 0
    }

    static let live = KitCommandSystem(
        brew: { brew, arguments, environment, printed in
            let result = try await runProcess(brew, arguments, environment: environment, timeout: 600, output: printed)
            return (result.status, result.stdout + result.stderr)
        },
        trash: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })
}

/// Carries out a confirmed plan. Every change it makes checks the
/// permission first, so a development or channel build changes nothing.
struct KitCommandInstaller: Sendable {
    let allowed: Bool
    let places: KitCommandPlaces
    var system = KitCommandSystem.live

    /// Runs `plan`'s steps in order with the login shell's environment,
    /// stopping at the first that fails.
    func run(_ plan: KitCommandPlan, environment: [String: String],
             printed: @escaping @Sendable (String) -> Void = { _ in }) async throws(KitCommandError) {
        guard allowed else { throw .notAllowed }
        for step in plan.steps {
            switch step {
            case .uninstallFormula(let brew): try await uninstallFormula(brew, environment: environment, printed: printed)
            case .replace(let url, let identity): try replace(url, identity: identity)
            case .link(let url): try link(url)
            case .addPath(let profile): try addPath(to: profile)
            }
        }
    }

    func uninstallFormula(_ brew: URL, environment: [String: String],
                          printed: @escaping @Sendable (String) -> Void) async throws(KitCommandError) {
        guard allowed else { throw .notAllowed }
        let result: (status: Int32, output: String)
        do {
            result = try await system.brew(brew, ["uninstall", KitCommandPlan.formula], environment, printed)
        } catch {
            throw .brewFailed(output: error.localizedDescription)
        }
        guard result.status == 0 else {
            let lines = result.output.split(whereSeparator: \.isNewline).suffix(3).joined(separator: "\n")
            throw .brewFailed(output: lines.isEmpty ? "brew exited with status \(result.status)" : lines)
        }
    }

    /// Links Kit's `kit` at `url`, replacing only a link Kit made. A file
    /// that appears there meanwhile, or replaces the link Kit checked, is
    /// left in place.
    func link(_ url: URL) throws(KitCommandError) {
        guard allowed else { throw .notAllowed }
        let manager = FileManager.default
        let name = places.abbreviated(url)
        let existing = FileIdentity(url)
        if existing != nil, !isKitsLink(url) { throw .linkExists(name) }
        let directory = url.deletingLastPathComponent()
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw .failed("Kit couldn’t create \(places.abbreviated(directory)): \(error.localizedDescription)")
        }
        let (temporary, ours) = try temporaryLink(at: directory.appendingPathComponent(".kit-link-\(UUID().uuidString)"))
        guard let existing else {
            // Never replaces what appeared since the check.
            guard system.rename(temporary, url, RENAME_EXCL) else {
                let code = errno
                Self.remove(temporary, ifStill: ours)
                throw code == EEXIST ? .linkExists(name) : .failed("Kit couldn’t link \(name): \(String(cString: strerror(code)))")
            }
            return
        }
        // Swaps in the new link, then checks that what came out is the link
        // Kit checked; anything else goes back.
        guard system.rename(temporary, url, RENAME_SWAP) else {
            let reason = String(cString: strerror(errno))
            Self.remove(temporary, ifStill: ours)
            throw .failed("Kit couldn’t link \(name): \(reason)")
        }
        guard FileIdentity(temporary) == existing else {
            throw putBack(temporary, at: url, ours: ours,
                          because: "\(name) changed while Kit was linking it.")
        }
        Self.remove(temporary, ifStill: existing)
    }

    /// Moves the file at `url`, which must still be the one the user
    /// confirmed, to the Trash and links Kit's `kit` in its place. The link
    /// takes its place in one step, and the file goes back if it can't be
    /// moved to the Trash.
    func replace(_ url: URL, identity: FileIdentity) throws(KitCommandError) {
        guard allowed else { throw .notAllowed }
        let name = places.abbreviated(url)
        guard FileIdentity(url) == identity else { throw .failed("\(name) changed since you confirmed. Check again.") }
        let manager = FileManager.default
        // A folder beside the file holds it on its way to the Trash, under
        // its own name.
        let holding = url.deletingLastPathComponent().appendingPathComponent(".kit-replace-\(UUID().uuidString)")
        do {
            try manager.createDirectory(at: holding, withIntermediateDirectories: false)
        } catch {
            throw .failed("Kit can’t write in \(places.abbreviated(url.deletingLastPathComponent())).")
        }
        let (swapped, ours) = try temporaryLink(at: holding.appendingPathComponent("link"))
        guard system.rename(swapped, url, RENAME_SWAP) else {
            let reason = String(cString: strerror(errno))
            Self.remove(swapped, ifStill: ours)
            rmdir(holding.path)
            throw .failed("Kit couldn’t link \(name): \(reason)")
        }
        guard FileIdentity(swapped) == identity else {
            throw putBack(swapped, at: url, ours: ours, holding: holding,
                          because: "\(name) changed since you confirmed.")
        }
        let original = holding.appendingPathComponent(url.lastPathComponent)
        guard system.rename(swapped, original, RENAME_EXCL) else {
            throw putBack(swapped, at: url, ours: ours, holding: holding,
                          because: "Kit couldn’t move \(name) to the Trash.")
        }
        do {
            try system.trash(original)
        } catch {
            throw putBack(original, at: url, ours: ours, holding: holding,
                          because: "Kit couldn’t move \(name) to the Trash: \(error.localizedDescription)")
        }
        rmdir(holding.path)
    }

    /// Appends the `PATH` line to `profile` unless it is already there. The
    /// rest of the file, its line ending, and its permissions stay as they
    /// were. The new file takes the old one's place in one step, and the
    /// old one goes back if the profile changed while Kit wrote it. A
    /// profile that is a link, as dotfile managers make, is changed where it
    /// leads.
    func addPath(to profile: URL) throws(KitCommandError) {
        guard allowed else { throw .notAllowed }
        let file = profile.resolvingSymlinksInPath()
        let manager = FileManager.default
        let name = places.abbreviated(profile)
        let existing = FileIdentity(file)
        var contents = Data()
        var permissions = 0o644
        if existing != nil {
            do {
                contents = try Data(contentsOf: file)
                permissions = (try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? permissions
            } catch {
                throw .failed("Kit couldn’t read \(name): \(error.localizedDescription)")
            }
        }
        guard let updated = Self.appendingPathLine(to: contents) else { return }
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).kit-\(UUID().uuidString)")
        guard manager.createFile(atPath: temporary.path, contents: updated, attributes: [.posixPermissions: permissions]),
              let ours = FileIdentity(temporary) else {
            throw .failed("Kit couldn’t write \(name).")
        }
        guard let existing else {
            guard system.rename(temporary, file, RENAME_EXCL) else {
                let code = errno
                Self.remove(temporary, ifStill: ours)
                throw code == EEXIST ? .failed("\(name) changed while Kit was editing it. Check again.")
                    : .failed("Kit couldn’t write \(name): \(String(cString: strerror(code)))")
            }
            return
        }
        guard system.rename(temporary, file, RENAME_SWAP) else {
            let reason = String(cString: strerror(errno))
            Self.remove(temporary, ifStill: ours)
            throw .failed("Kit couldn’t write \(name): \(reason)")
        }
        // What came out must be the file Kit read.
        guard FileIdentity(temporary) == existing, (try? Data(contentsOf: temporary)) == contents else {
            throw putBack(temporary, at: file, ours: ours, because: "\(name) changed while Kit was editing it.")
        }
        Self.remove(temporary, ifStill: existing)
    }

    /// Swaps `displaced`, what Kit moved out of `url`, back into place,
    /// then removes Kit's own item, `ours`, and the holding folder, only
    /// once what came back out is confirmed to be it. Otherwise nothing is
    /// removed, and the error says where Kit left what it moved; a leftover
    /// Kit couldn't remove is named too.
    private func putBack(_ displaced: URL, at url: URL, ours: FileIdentity, holding: URL? = nil,
                         because reason: String) -> KitCommandError {
        guard system.rename(displaced, url, RENAME_SWAP), FileIdentity(displaced) == ours else {
            return .failed(reason + " Kit couldn’t put it back, so it is in \(places.abbreviated(holding ?? displaced)).")
        }
        var removed = Self.remove(displaced, ifStill: ours)
        if removed, let holding { removed = rmdir(holding.path) == 0 }
        guard removed else {
            return .failed(reason + " Nothing changed, but Kit left \(places.abbreviated(holding ?? displaced)), which you can delete.")
        }
        return .failed(reason + " Nothing changed. Check again.")
    }

    /// Removes `url` while it is still the item `identity` names, and tells
    /// whether it is gone. Its name is a fresh UUID in a folder Kit just
    /// checked, so only a process aiming at it could swap it in between.
    @discardableResult
    private static func remove(_ url: URL, ifStill identity: FileIdentity) -> Bool {
        guard FileIdentity(url) == identity else { return false }
        return unlink(url.path) == 0
    }

    /// `contents` with the `PATH` line appended, or nil when a line of it
    /// already is. A file that doesn't end its last line gets one first.
    static func appendingPathLine(to contents: Data) -> Data? {
        let text = String(decoding: contents, as: UTF8.self)
        let lines = text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
        if lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == KitCommandPlan.pathLine }) { return nil }
        // The last line break's ending, in bytes: "\r\n" is one Character
        // in Swift.
        let newline = UInt8(ascii: "\n")
        let ending = contents.lastIndex(of: newline).map { $0 > contents.startIndex && contents[$0 - 1] == UInt8(ascii: "\r") }
            == true ? "\r\n" : "\n"
        var addition = contents.isEmpty || contents.last == newline ? "" : ending
        addition += KitCommandPlan.pathLine + ending
        return contents + Data(addition.utf8)
    }

    /// Whether the item at `url` is a link Kit made: one that leads into
    /// the home's server or Kit for Mac, even when its version is gone.
    private func isKitsLink(_ url: URL) -> Bool {
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { return false }
        let target = URL(fileURLWithPath: destination, relativeTo: url.deletingLastPathComponent()).standardizedFileURL
        let directory = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let resolved = URL(fileURLWithPath: destination, relativeTo: directory).standardizedFileURL
        return [target, resolved].contains { isInside($0, places.server) || isInside($0, places.includedBundle) }
    }

    /// A new link to Kit's `kit` at `temporary`, which a rename moves into
    /// place, and its identity.
    private func temporaryLink(at temporary: URL) throws(KitCommandError) -> (URL, FileIdentity) {
        do {
            try FileManager.default.createSymbolicLink(at: temporary, withDestinationURL: places.target)
        } catch {
            throw .failed("Kit can’t write in \(places.abbreviated(temporary.deletingLastPathComponent())).")
        }
        guard let identity = FileIdentity(temporary) else {
            throw .failed("Kit can’t write in \(places.abbreviated(temporary.deletingLastPathComponent())).")
        }
        return (temporary, identity)
    }
}

/// Reads a new login shell's environment, as the user's terminal would
/// start it.
struct LoginShell: Sendable {
    let shell: URL
    /// Where the shell starts: the user's home.
    let directory: URL
    /// What the shell inherits.
    var environment: [String: String] = ProcessInfo.processInfo.environment
    var timeout: TimeInterval = 10

    /// The account's login shell, or `/bin/zsh`.
    static var userShell: URL {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        }
        return URL(fileURLWithPath: "/bin/zsh")
    }

    /// Runs the shell as an interactive login shell and returns the
    /// environment it prints to a file of its own, so nothing its rc files
    /// print is mistaken for it.
    func read() async throws -> [String: String] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kit-shellenv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("environment")
        guard !target.path.contains("'"), !target.path.contains("\n") else {
            throw KitServerCommandError(message: "\(folder.path) can’t be quoted for a shell")
        }
        // What rc files print goes to a file, so a process one starts
        // that keeps it open doesn't keep the check waiting.
        let printed = folder.appendingPathComponent("printed")
        let result = try await runProcess(shell, ["-l", "-i", "-c", "/usr/bin/env -0 > '\(target.path)'"],
                                          environment: environment, directory: directory, timeout: timeout, grace: 2,
                                          outputFile: printed)
        guard result.status == 0 else {
            let output = (try? String(contentsOf: printed, encoding: .utf8)) ?? ""
            let line = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            throw KitServerCommandError(message: "\(shell.lastPathComponent) exited with status \(result.status)"
                                        + (line.isEmpty ? "" : ": \(line)"))
        }
        guard let data = try? Data(contentsOf: target) else {
            throw KitServerCommandError(message: "\(shell.lastPathComponent) printed no environment")
        }
        return Self.parse(data)
    }

    /// The variables in `env -0` output.
    static func parse(_ data: Data) -> [String: String] {
        var environment: [String: String] = [:]
        for entry in data.split(separator: 0) {
            let text = String(decoding: entry, as: UTF8.self)
            guard let equals = text.firstIndex(of: "="), equals != text.startIndex else { continue }
            environment[String(text[..<equals])] = String(text[text.index(after: equals)...])
        }
        return environment
    }
}
