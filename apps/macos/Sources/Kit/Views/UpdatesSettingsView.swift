import SwiftUI

/// Settings › Updates: Kit for Mac's version, where its update stands, and
/// Get beta updates (ADR 0078).
struct UpdatesSettingsView: View {
    @Environment(\.mica) private var theme
    var updater: AppUpdater = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Updates").font(.kit(size: 23, weight: .semibold))
                Text("Kit for Mac updates itself and the Kit Server it includes.").foregroundStyle(theme.muted)
            }
            let status = UpdatesStatus(updater)
            HStack(spacing: 20) {
                label(status.title, status.detail)
                Spacer(minLength: 0)
                if let action = status.action {
                    Button(action.title) { perform(action) }
                        .buttonStyle(FormButtonStyle())
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(minHeight: 52)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) }
            Toggle(isOn: Binding(get: { updater.betas }, set: { updater.setBetas($0) })) {
                label("Get beta updates", "Betas of the next release, before it’s out. Turning this off keeps your version until a newer release.")
            }
            .toggleStyle(FormSwitchStyle(trailing: true))
            .disabled(!updater.updates)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(minHeight: 52)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border) }
        }
    }

    private func perform(_ action: UpdatesStatus.Action) {
        switch action {
        case .check, .show: updater.checkFromMenu()
        case .relaunch: updater.relaunch()
        case .retry: updater.update()
        }
    }

    private func label(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.kit(size: 12)).foregroundStyle(theme.muted)
        }
    }
}

/// What Settings › Updates says about the update, and its one action.
struct UpdatesStatus: Equatable {
    enum Action: Equatable {
        case check, show, relaunch, retry

        var title: String {
            switch self {
            case .check: "Check Now"
            case .show: "Update…"
            case .relaunch: "Relaunch to Update"
            case .retry: "Try Again"
            }
        }
    }

    let title: String
    let detail: String
    let action: Action?

    init(title: String, detail: String, action: Action?) {
        (self.title, self.detail, self.action) = (title, detail, action)
    }

    @MainActor init(_ updater: AppUpdater) {
        guard updater.updates, let current = updater.current else {
            title = "Kit for Mac"
            detail = "Development builds don’t check for updates."
            action = nil
            return
        }
        title = "Kit \(current)"
        switch updater.state {
        case .idle:
            (detail, action) = ("Kit checks for updates every two hours.", .check)
        case .available(let release):
            (detail, action) = ("Kit \(release.version) is available.", .show)
        case .updating(let release, let progress):
            (detail, action) = ("Downloading Kit \(release.version)…" + (progress.map { " \(Int($0 * 100))%" } ?? ""), nil)
        case .ready(let release):
            (detail, action) = ("Kit \(release.version) is ready. It installs when you relaunch or quit.", .relaunch)
        case .failed(_, let failure):
            (detail, action) = (failure.title, .retry)
        }
    }
}
