import SwiftUI

/// Settings › Updates: Kit for Mac's version, where its update stands, and
/// Get beta updates (ADR 0078), which also takes Kit Server release
/// candidates (ADR 0079).
struct UpdatesSettingsView: View {
    @Environment(\.mica) private var theme
    var updater: AppUpdater = .shared
    var serverUpdater: KitServerUpdater = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Updates").font(.kit(size: 23, weight: .semibold))
                Text("Kit for Mac and Kit Server update separately. Settings › Servers shows Kit Server’s version.")
                    .foregroundStyle(theme.muted)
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
            Toggle(isOn: Binding(get: { updater.betas }, set: { on in
                updater.setBetas(on)
                Task { await serverUpdater.check() }
            })) {
                label("Get beta updates",
                      "Betas of Kit for Mac and Kit Server, before they’re out. Turning this off keeps your versions until newer releases.")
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
        case .check:
            updater.checkFromMenu()
            Task { await serverUpdater.check() }
        case .show: updater.checkFromMenu()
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
