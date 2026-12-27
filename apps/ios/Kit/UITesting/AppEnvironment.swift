import Foundation
import KitClient

/// The top-level services `KitApp` wires into its SwiftUI environment.
///
/// Production always uses `.live()`. In Debug builds, setting
/// `KIT_UITEST_SCENARIO` in the launch environment swaps in an in-memory
/// `StubServer` with isolated temp storage so UI tests run without pairing,
/// Keychain access, or a live Kit server.
@MainActor
struct AppEnvironment {
    let servers: ServerStore
    let sessions: SessionsStore
    let dictation: SessionDictation

    static func launch() -> AppEnvironment {
        #if DEBUG
        if let name = ProcessInfo.processInfo.environment["KIT_UITEST_SCENARIO"], !name.isEmpty,
           let scenario = UITestScenarios.make(name) {
            return stub(scenario)
        }
        #endif
        return live()
    }

    static func live() -> AppEnvironment {
        // Before anything reads the servers, drafts, or what's been seen.
        SharedStorage.moveIntoGroup()
        let servers = ServerStore.live()
        #if DEBUG
        // Legacy live-server UI tests start without the drafts earlier tests left.
        if ProcessInfo.processInfo.environment["KIT_FORGET_DRAFTS"] == "1" { SessionDrafts().forgetAll() }
        #endif
        let sessions = SessionsStore.live()
        return AppEnvironment(servers: servers, sessions: sessions, dictation: SessionDictation(drafts: sessions.drafts))
    }

    #if DEBUG
    private static func stub(_ scenario: UITestScenario) -> AppEnvironment {
        let list = FileManager.default.temporaryDirectory
            .appendingPathComponent("kit-uitest-\(UUID().uuidString)-servers.json")
        let tokens = StubDeviceTokens()
        for server in scenario.servers {
            try? SavedServerList.add(server, to: list)
            try? tokens.save("kit_device_stub", for: PairedServers.credential(server.name), url: server.address)
        }
        let defaults = UserDefaults(suiteName: "kit.uitest.scenario.\(scenario.name)") ?? .standard
        let drafts = SessionDrafts(defaults: defaults)
        if ProcessInfo.processInfo.environment["KIT_KEEP_DRAFTS"] != "1"
            || ProcessInfo.processInfo.environment["KIT_FORGET_DRAFTS"] == "1" {
            drafts.forgetAll()
        }
        let servers = ServerStore(list: list, tokens: tokens, connector: scenario.network)
        let sessions = SessionsStore(
            network: scenario.network,
            seen: SeenSessions(defaults: UserDefaults(suiteName: "kit.uitest.seen.\(UUID().uuidString)") ?? .standard),
            drafts: drafts
        )
        return AppEnvironment(servers: servers, sessions: sessions, dictation: SessionDictation(drafts: sessions.drafts))
    }
    #endif
}
