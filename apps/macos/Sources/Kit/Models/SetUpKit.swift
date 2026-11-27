import AppKit
import Foundation
import Observation

/// What started a server Kit for Mac didn't, as the Server item names it,
/// such as "Homebrew’s kit".
func kitServerStarter(_ executable: URL?, places: KitCommandPlaces?) -> String {
    guard let executable else { return "another kit" }
    if let places {
        switch KitCommand.classify(executable, places: places) {
        case .kits: return "Kit for Mac’s kit"
        case .homebrew: return "Homebrew’s kit"
        case .other(let url): return "the kit at \(places.abbreviated(url))"
        case .none: break
        }
    }
    return "the kit at \(executable.path)"
}

/// The Set up Kit checklist's Server item (ADR 0076).
struct SetUpKitServerItem: Equatable {
    enum Action: Hashable {
        /// Asks inside the item before restarting.
        case restartNow
        case cancelRestart
        case confirmRestart
        case openLog
        case tryAgain
    }

    let mark: SetUpKitMark
    let title: String
    let detail: String
    var note: String?
    var actions: [Action] = []
    /// The actions sit under the text, as a question or a failure's do.
    var actionsBelow = false

    init(included: IncludedKitServer, status: KitServerStatus?, running: Bool?, phase: KitServerModel.Phase,
         confirming: Bool, places: KitCommandPlaces?) {
        let next = "Kit Server \(included.version) under Kit for Mac"
        if case .restarting(let from, _) = phase {
            (mark, title) = (.working, "Restarting Kit Server…")
            detail = from.map { "Stopping Kit \($0), then starting Kit Server \(included.version)." }
                ?? "Starting Kit Server \(included.version)."
            return
        }
        if phase == .starting {
            (mark, title, detail) = (.working, "Starting Kit Server…", "")
            return
        }
        if confirming, let status, running == true {
            (mark, title, actions, actionsBelow) = (.open, "Restart Kit Server?", [.cancelRestart, .confirmRestart], true)
            let stops = switch status.activity {
            case nil: "Kit \(status.kitVersion) can’t report whether sessions are working. Restarting stops anything running there"
            case let activity? where activity.idle:
                "No session is working or waiting on you. Restarting stops Kit \(status.kitVersion)"
            case let activity?: KitServerPanelPresentation.sentence(activity) + " Restarting stops them and Kit \(status.kitVersion)"
            }
            detail = stops + ", then starts \(next)."
            return
        }
        if case .failed(let version, let reason) = phase {
            (mark, actionsBelow) = (.failed, true)
            if running == true {
                (title, detail, actions) = ("Kit Server couldn’t restart", reason, [.openLog, .restartNow])
            } else {
                title = "Kit Server \(version ?? included.version) didn’t start"
                detail = reason + " Tabs on this Mac wait until it runs."
                actions = [.openLog, .tryAgain]
            }
            return
        }
        guard let status else {
            (mark, title, detail) = running == false
                ? (.failed, "Kit Server isn’t running", "Tabs on this Mac wait until it runs.")
                : (.working, "Server", "Checking this Mac’s server…")
            if running == false { actions = [.tryAgain] }
            return
        }
        if status.installed {
            (mark, title, detail) = (.done, "Server", "Kit Server \(status.kitVersion), run by Kit for Mac under launchd")
            return
        }
        mark = .open
        title = "Server"
        detail = "Kit \(status.kitVersion), started by \(kitServerStarter(status.executable, places: places))"
        let sessions = status.activity.map { $0.idle ? "" : " " + KitServerPanelPresentation.sentence($0) } ?? ""
        note = "Restarting starts \(next).\(sessions)"
        actions = [.restartNow]
    }
}

/// How a checklist item stands.
enum SetUpKitMark: Equatable {
    case open
    case working
    case failed
    case done
}

/// The Set up Kit checklist's Command line item (ADR 0076).
struct SetUpKitCommandItem: Equatable {
    enum Action: Hashable {
        /// Confirms, then carries out the plan.
        case perform(String)
        case copyCommand
        case checkAgain
    }

    let mark: SetUpKitMark
    let title: String
    let detail: String
    /// The `kit` it found, in monospace.
    var path: String?
    /// What that `kit` means for terminals.
    var note: String?
    /// What a command printed, in monospace.
    var output: String?
    /// A command to run in a terminal.
    var command: String?
    var actions: [Action] = []
    var actionsBelow = false

    init(_ state: SetUpKitModel.CommandLine, places: KitCommandPlaces, plan: KitCommandPlan?) {
        switch state {
        case .unchecked, .checking:
            (mark, title, detail) = (.working, "Command line", "Checking your shell…")
        case .unreadable(let reason):
            (mark, title, detail, actions, actionsBelow) = (.failed, "Kit couldn’t read your shell", reason, [.checkAgain], true)
        case .working(let plan, let printed):
            (mark, title) = (.working, plan.workingTitle)
            if case .switchFromHomebrew = plan.kind {
                detail = "Uninstalling Homebrew’s formula"
                let last = printed.split(whereSeparator: \.isNewline).last.map(String.init)
                output = (["$ brew uninstall \(KitCommandPlan.formula)"] + (last.map { [$0] } ?? [])).joined(separator: "\n")
            } else {
                detail = ""
            }
        case .failed(let plan, .brewFailed(let printed)):
            (mark, title, detail) = (.failed, "Homebrew couldn’t uninstall kit", "Nothing else changed. Run this in Terminal, then check again:")
            _ = plan
            output = printed
            command = "brew uninstall \(KitCommandPlan.formula)"
            (actions, actionsBelow) = ([.copyCommand, .checkAgain], true)
        case .failed(let plan, let error):
            mark = .failed
            title = switch plan.kind {
            case .switchFromHomebrew: "Kit couldn’t switch to its kit"
            case .replace: "Kit couldn’t use its kit"
            case .install: "Kit couldn’t install the kit command"
            }
            detail = error.localizedDescription
            (actions, actionsBelow) = ([.checkAgain], true)
        case .checked(let report):
            path = report.command.path.map(places.abbreviated)
            switch report.command {
            case .kits:
                (mark, title, detail) = (.done, "Command line", "kit is Kit for Mac’s, checked in a new login shell")
                return
            case .homebrew:
                detail = "kit is Homebrew’s formula"
                note = Self.terminalsNote
            case .other:
                detail = plan?.blocked != nil ? "Kit can’t replace this kit: its folder isn’t writable"
                    : "kit is a copy Kit for Mac didn’t install"
                note = Self.terminalsNote
            case .none:
                detail = Self.linkedOffPath(report, places: places)
                    ? "kit is linked in ~/.local/bin, which isn’t on your shell’s PATH"
                    : "Your shell has no kit command"
            }
            (mark, title) = (.open, "Command line")
            if let plan { actions = [.perform(plan.actionTitle)] }
        }
    }

    /// Terminals, Kit's own tabs included, run the shell's `kit`, which
    /// Kit for Mac doesn't update (ADR 0076).
    static let terminalsNote = "Terminals, including Kit’s, run this kit, which can fall behind Kit Server after an update."

    /// Whether Kit's link is in `~/.local/bin` but the shell doesn't look
    /// there, as after adding the `PATH` line to a profile another resets.
    private static func linkedOffPath(_ report: LoginShellReport, places: KitCommandPlaces) -> Bool {
        !report.hasOnPath(places.localBin) && places.isKits(places.link)
            && FileManager.default.fileExists(atPath: places.link.path)
    }
}

/// The Set up Kit checklist: whether this Mac's server and the login
/// shell's `kit` are Kit for Mac's, and the action that makes each so.
/// Nothing changes without the user's confirmation; checking runs a login
/// shell and reads the server, and changes nothing. A build that
/// `SetUpKitPermission` refuses has no checklist and changes nothing.
@MainActor @Observable
final class SetUpKitModel {
    static let shared = SetUpKitModel()

    enum CommandLine: Equatable {
        case unchecked
        case checking
        case checked(LoginShellReport)
        /// The login shell couldn't be read.
        case unreadable(String)
        /// A confirmed plan runs; `printed` is what it has printed.
        case working(KitCommandPlan, printed: String)
        case failed(KitCommandPlan, KitCommandError)
    }

    /// Whether this build may change anything (`SetUpKitPermission`).
    let allowed: Bool
    let server: KitServerModel
    let places: KitCommandPlaces?
    private(set) var commandLine = CommandLine.unchecked
    /// Restart Now is asking inside the Server item.
    var confirmingRestart = false
    /// Whether the windows the app restores have opened.
    var windowsRestored = false
    /// A window shows the sheet now.
    private(set) var sheetShowing = false

    @ObservationIgnored private let installer: KitCommandInstaller?
    @ObservationIgnored private let readShell: @Sendable () async throws -> [String: String]
    @ObservationIgnored private let shell: URL
    @ObservationIgnored private let writable: (URL) -> Bool
    @ObservationIgnored private let defaults: UserDefaults
    /// The Server item was open, so it stays in the checklist as it restarts.
    @ObservationIgnored private var serverWasOpen = false

    static let sheetDismissedKey = "SetUpKitSheetDismissed"

    init(server: KitServerModel = .shared, allowed: Bool? = nil,
         userHome: URL = FileManager.default.homeDirectoryForCurrentUser, shell: URL = LoginShell.userShell,
         readShell: (@Sendable () async throws -> [String: String])? = nil, system: KitCommandSystem = .live,
         writable: @escaping (URL) -> Bool = { FileManager.default.isWritableFile(atPath: $0.path) },
         defaults: UserDefaults = .standard) {
        self.server = server
        let allowed = allowed ?? SetUpKitPermission.allows(server.included)
        self.allowed = allowed && server.included != nil
        let places = server.included.map { KitCommandPlaces(userHome: userHome, server: $0) }
        self.places = places
        installer = places.map { KitCommandInstaller(allowed: allowed, places: $0, system: system) }
        let directory = userHome
        self.readShell = readShell ?? { try await LoginShell(shell: shell, directory: directory).read() }
        self.shell = shell
        self.writable = writable
        self.defaults = defaults
    }

    // MARK: Items

    var serverItem: SetUpKitServerItem? {
        guard allowed, let included = server.included else { return nil }
        return SetUpKitServerItem(included: included, status: server.status, running: server.running,
                                  phase: server.phase, confirming: confirmingRestart, places: places)
    }

    var commandItem: SetUpKitCommandItem? {
        guard allowed, let places else { return nil }
        return SetUpKitCommandItem(commandLine, places: places, plan: plan)
    }

    /// The action the Command line item offers, for what the shell found.
    var plan: KitCommandPlan? {
        guard allowed, let places, case .checked(let report) = commandLine else { return nil }
        return KitCommandPlan.make(for: report, places: places, shell: shell, writable: writable)
    }

    /// Whether the server runs Kit for Mac's installed version.
    var serverDone: Bool { server.status?.installed == true }

    /// Whether the Server item needs the user: a server Kit for Mac didn't
    /// start runs, or the item's restart is under way or failed.
    var serverOpen: Bool {
        if serverDone { return false }
        if server.status != nil { return true }
        return serverWasOpen && server.phase != .idle
    }

    /// Whether the Command line item needs the user.
    var commandLineOpen: Bool {
        switch commandLine {
        case .unchecked, .checking: false
        case .checked(let report): if case .kits = report.command { false } else { true }
        case .unreadable, .working, .failed: true
        }
    }

    /// Whether the checklist shows: either item needs the user.
    var open: Bool { allowed && (serverOpen || commandLineOpen) }

    /// Whether both items have been checked, so the checklist is complete.
    var checked: Bool {
        guard server.running != nil, server.phase == .idle else { return false }
        switch commandLine {
        case .unchecked, .checking: return false
        default: return true
        }
    }

    /// How many items still need the user, as the checklist summarizes it.
    var summary: String {
        switch [serverOpen, commandLineOpen].filter({ $0 }).count {
        case 0: "Kit for Mac runs this Mac’s server and kit command."
        case 1: "One thing on this Mac still uses another Kit."
        default: "Two things on this Mac still use another Kit."
        }
    }

    // MARK: First-launch sheet

    /// Whether a window should show the checklist now: once per
    /// installation, after the restored windows have opened and both items
    /// have been checked, while one needs the user.
    var sheetPending: Bool {
        allowed && !sheetShowing && windowsRestored && checked && open
            && !defaults.bool(forKey: Self.sheetDismissedKey)
    }

    /// Claims the sheet for one window: true only for the first window to
    /// ask while it is pending.
    func claimSheet() -> Bool {
        guard sheetPending else { return false }
        sheetShowing = true
        return true
    }

    /// The user closed the sheet with Later or Done; it doesn't show again.
    func sheetDismissed() {
        defaults.set(true, forKey: Self.sheetDismissedKey)
        sheetShowing = false
    }

    /// The sheet's window closed without the user dismissing it, as when
    /// Kit quits; it shows again on the next launch.
    func sheetClosed() { sheetShowing = false }

    // MARK: Actions

    /// Reads a new login shell to find its `kit`. It changes nothing.
    func check() async {
        guard allowed, let places else { return }
        switch commandLine {
        case .checking, .working: return
        default: break
        }
        commandLine = .checking
        do {
            let environment = try await readShell()
            commandLine = .checked(LoginShellReport(environment: environment, places: places))
        } catch {
            commandLine = .unreadable(error.localizedDescription)
        }
    }

    /// Carries out `plan`, which the user confirmed, then checks again from
    /// a new login shell.
    func perform(_ plan: KitCommandPlan) async {
        guard allowed, let installer, case .checked(let report) = commandLine, plan == self.plan else { return }
        commandLine = .working(plan, printed: "")
        let buffer = PrintedBuffer()
        do {
            try await installer.run(plan, environment: report.environment) { [weak self] text in
                let printed = buffer.append(text)
                Task { @MainActor in self?.printed(printed, by: plan) }
            }
        } catch {
            commandLine = .failed(plan, error)
            return
        }
        commandLine = .unchecked
        await check()
    }

    private func printed(_ text: String, by plan: KitCommandPlan) {
        guard case .working(let running, let shown) = commandLine, running == plan, text.count > shown.count else { return }
        commandLine = .working(plan, printed: text)
    }

    /// Restarts the server, as the user confirmed inside the Server item.
    func restartServer() async {
        guard allowed else { return }
        confirmingRestart = false
        serverWasOpen = true
        await server.restart()
    }
}

/// What a running command has printed so far, which its output callbacks
/// append to from any thread.
private final class PrintedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ more: String) -> String {
        lock.withLock {
            text += more
            return text
        }
    }
}
