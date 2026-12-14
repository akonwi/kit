import AppKit
import KitConversationUI
import SwiftUI

/// What Settings › Servers says about this Mac's Kit Server (ADR 0076,
/// ADR 0079).
struct KitServerPanelPresentation: Equatable {
    enum Action: Hashable {
        /// Asks before restarting, with the sessions it stops.
        case restart(primary: Bool)
        case start
        case tryAgain
        case openLog
        /// Downloads a Kit Server update that failed again.
        case retryUpdate
    }

    let title: String
    let detail: String
    /// The title reads as a problem.
    let warning: Bool
    let actions: [Action]
    /// A spinner instead of actions while a command runs.
    let working: Bool
    /// A Kit Server update downloads, with an accent spinner.
    private(set) var downloading = false
    /// A download's fraction beside the spinner, once known.
    private(set) var progress: Double?
    /// The full error behind a failed update, for its tooltip.
    private(set) var help: String?
    /// Why the server couldn't read the login shell's environment.
    let environmentWarning: String?

    /// `restartsWhenIdle` is the automatic setting; `waitsForIdle` whether
    /// it applies to the running server. `update` is a Kit Server update
    /// in progress or failed, and `needsApp` a newer Kit Server only a newer
    /// Kit for Mac brings (ADR 0079).
    init(included: IncludedKitServer, status: KitServerStatus?, running: Bool?, phase: KitServerModel.Phase,
         waitsForIdle: Bool, restartsWhenIdle: Bool = false, update: KitServerUpdater.State = .idle,
         needsApp: String? = nil) {
        environmentWarning = status?.environmentWarning
        switch phase {
        case .starting:
            (title, detail, warning, actions, working) = ("Starting Kit Server…", "", false, [], true)
            return
        case .restarting(let from, let to):
            let detail = switch (from, to) {
            case (let from?, let to?): "Stopping \(from), then starting \(to)."
            case (nil, let to?): "Starting \(to)."
            case (let from?, nil): "Stopping \(from), then starting it again."
            case (nil, nil): ""
            }
            (title, self.detail, warning, actions, working) = ("Restarting Kit Server…", detail, false, [], true)
            return
        case .failed(let version, let reason):
            if running == true {
                (title, detail, warning, actions, working) = (
                    "Kit Server couldn’t restart", reason, true, [.openLog, .restart(primary: true)], false)
            } else {
                (title, detail, warning, actions, working) = (
                    version.map { "Kit Server \($0) didn’t start" } ?? "Kit Server didn’t start", reason, true,
                    [.openLog, .tryAgain], false)
            }
            return
        case .idle:
            break
        }
        guard let running else {
            (title, detail, warning, actions, working) = ("Kit Server \(included.version)", "Checking this Mac’s server…", false, [], true)
            return
        }
        guard running, let status else {
            (title, detail, warning, actions, working) = (
                "Kit Server isn’t running", "Tabs on this Mac wait until it runs.", true, [.start], false)
            return
        }
        switch update {
        case .downloading(let version, let progress):
            (title, detail, warning, actions, working) = (
                "Downloading Kit Server \(version)…", "This Mac’s server runs \(status.kitVersion) until you restart it.",
                false, [], true)
            downloading = true
            self.progress = progress
            return
        case .failed(let version, let reason, let message):
            (title, detail, warning, actions, working) = (
                "Kit Server \(version) couldn’t download",
                "\(reason.sentence) This Mac’s server keeps running \(status.kitVersion).", true, [.retryUpdate], false)
            help = message.isEmpty ? nil : message
            return
        case .idle:
            break
        }
        working = false
        warning = false
        if let waiting = status.waitingVersion {
            if waitsForIdle, let activity = status.activity {
                title = "Kit Server \(waiting) restarts when idle"
                detail = activity.idle ? "Restarting now." : KitServerPanelPresentation.sentence(activity)
                actions = [.restart(primary: false)]
            } else {
                title = "Kit Server \(waiting) is ready: restart to use it"
                detail = restartsWhenIdle && !status.installed
                    ? "This Mac’s server runs \(status.kitVersion), which another kit started, so it restarts only when you ask. Restarting stops work running there."
                    : "This Mac’s server runs \(status.kitVersion). Restarting stops work running there."
                actions = [.restart(primary: true)]
            }
        } else {
            title = "Kit Server \(status.kitVersion)"
            detail = needsApp.map { "Running on this Mac. Kit Server \($0) comes with the next Kit for Mac." }
                ?? "Running on this Mac."
            actions = [.restart(primary: false)]
        }
    }

    /// How many sessions a restart stops, such as "2 sessions are working
    /// and 1 is waiting on you."
    static func sentence(_ activity: KitServerStatus.Activity) -> String {
        let working = activity.working, waiting = activity.waiting
        switch (working, waiting) {
        case (0, 0):
            return "No session is working or waiting on you."
        case (_, 0):
            return working == 1 ? "1 session is working." : "\(working) sessions are working."
        case (0, _):
            return waiting == 1 ? "1 session is waiting on you." : "\(waiting) sessions are waiting on you."
        default:
            let first = working == 1 ? "1 session is working" : "\(working) sessions are working"
            return first + " and \(waiting) " + (waiting == 1 ? "is" : "are") + " waiting on you."
        }
    }

    /// What Restart Server… says before it restarts the server.
    static func confirmation(_ status: KitServerStatus) -> String {
        let then = status.waitingVersion.map { "starts Kit Server \($0)" } ?? "starts it again"
        guard let activity = status.activity else {
            return "Kit \(status.kitVersion) can’t report whether sessions are working. Restarting stops anything running there, then \(then)."
        }
        if activity.idle {
            return "No session is working or waiting on you. Restarting stops the server, then \(then)."
        }
        return sentence(activity) + " Restarting stops them, then \(then)."
    }
}

/// This Mac's Kit Server above the server list: what runs, what waits for a
/// restart, and whether it restarts on its own when idle.
struct KitServerPanel: View {
    @Environment(\.mica) private var theme
    let model: KitServerModel
    var updater: KitServerUpdater = .shared
    let included: IncludedKitServer
    let restart: () -> Void

    var body: some View {
        let presentation = KitServerPanelPresentation(included: included, status: model.status, running: model.running,
                                                      phase: model.phase, waitsForIdle: model.waitsForIdle,
                                                      restartsWhenIdle: model.restartsWhenIdle, update: updater.state,
                                                      needsApp: updater.needsApp)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(presentation.title).font(.kit(size: 13, weight: .semibold))
                        .foregroundStyle(presentation.warning ? theme.warning : theme.text)
                    if !presentation.detail.isEmpty {
                        Text(presentation.detail).font(.kit(size: 12)).foregroundStyle(theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let environment = presentation.environmentWarning {
                        Text(environment).font(.kit(size: 12)).foregroundStyle(theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(presentation.help ?? "")
                if presentation.working {
                    HStack(spacing: 7) {
                        KitSpinner(nil).foregroundStyle(presentation.downloading ? theme.accent : theme.text)
                        if let progress = presentation.progress {
                            Text("\(Int(progress * 100))%").font(.kit(size: 11, design: .monospaced))
                                .foregroundStyle(theme.muted)
                        }
                    }
                    .frame(height: 28)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(presentation.progress.map { "Downloading, \(Int($0 * 100)) percent" } ?? "Working")
                } else {
                    HStack(spacing: 8) {
                        ForEach(presentation.actions, id: \.self) { action($0) }
                    }
                    .fixedSize()
                }
            }
            .padding(14)
            Rule()
            Toggle(isOn: Binding(get: { model.restartsWhenIdle }, set: { model.restartsWhenIdle = $0 })) {
                HStack(spacing: 8) {
                    Text("Restart automatically when idle")
                    Text("when no session is working or waiting on you").font(.kit(size: 12)).foregroundStyle(theme.muted)
                }
            }
            .toggleStyle(FormSwitchStyle())
            .padding(.horizontal, 14).padding(.vertical, 12)
        }
        .background(theme.raised)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Kit Server")
        .task { await model.refresh() }
    }

    @ViewBuilder private func action(_ action: KitServerPanelPresentation.Action) -> some View {
        switch action {
        case .restart(let primary):
            Button("Restart Server…", action: restart)
                .buttonStyle(FormButtonStyle(fill: primary ? .primary : .raised))
        case .start:
            Button("Start Server") { Task { await model.tryAgain() } }
                .buttonStyle(FormButtonStyle(fill: .primary))
        case .tryAgain:
            Button("Try Again") { Task { await model.tryAgain() } }
                .buttonStyle(FormButtonStyle(fill: .primary))
        case .openLog:
            Button("Open Server Log") { NSWorkspace.shared.open(included.log) }
                .buttonStyle(FormButtonStyle())
        case .retryUpdate:
            Button("Try Again") { Task { await updater.retry() } }
                .buttonStyle(FormButtonStyle(fill: .primary))
        }
    }
}

/// Asks before restarting this Mac's Kit Server, with what it stops.
struct RestartKitServerDialog: View {
    let model: KitServerModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            DialogHeading(title: "Restart Kit Server?",
                          message: model.status.map(KitServerPanelPresentation.confirmation) ?? "Kit Server isn’t running.")
            Rule()
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: close).buttonStyle(FormButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Restart") {
                    close()
                    Task { await model.restart() }
                }
                .buttonStyle(FormButtonStyle(fill: .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(model.status == nil)
            }
        }
        // The count is read again, since work may have started or ended.
        .task { await model.refresh() }
    }
}
