import Foundation
import Testing
@testable import Kit

/// The In Sidebar inventory grouped by server, whenever the app knows more
/// than one.
@MainActor struct SessionSidebarServerGroupsTests {
    @Test func retryReplacesCreationButLeavesSSHRecoveryInTheLauncher() {
        let identity = ServerIdentity(id: "server_" + String(repeating: "a", count: 32), instance: "i",
                                      kitVersion: "0.48.0", protocolVersion: kitWireVersion,
                                      machine: String(repeating: "b", count: 64), home: "/Users/kit")
        #expect(SessionSidebar.offersRetry(.connected(identity), catalogFailed: false) == false)
        #expect(SessionSidebar.offersRetry(.connected(identity), catalogFailed: true))
        #expect(SessionSidebar.offersRetry(.reconnecting(identity, retry: .now), catalogFailed: false))
        #expect(SessionSidebar.offersRetry(.unreachable(reason: "Offline", retry: nil), catalogFailed: false))
        for status in [ServerStatus.signInRequired, .serverStopped] {
            #expect(!SessionSidebar.offersRetry(status, catalogFailed: true))
            #expect(LauncherServerOption.available(status))
        }
    }

    private func entry(_ id: String, parent: String? = nil, day: Int) -> SessionExcerpt {
        SessionExcerpt(id: id, title: id, parentSessionID: parent, sourceTitle: "", model: "", thinking: "",
                       workspace: "kit", date: "2026-01-0\(day)T00:00:00Z", messages: [])
    }

    private func id(_ session: String, on server: String = SessionWindowModel.defaultServer) -> SessionIdentity {
        SessionIdentity(server: server, session: session)
    }

    /// This Mac, then devbox and studio, none of which can be reached.
    private func directory() -> ServerDirectory {
        ServerDirectory(home: URL(fileURLWithPath: "/tmp/kit-home"),
                        saved: { [SavedServer(name: "devbox", kind: .home, address: "/tmp/devbox"),
                                  SavedServer(name: "studio", kind: .home, address: "/tmp/studio")] }) { name, connector in
            ServerConnection(client: ServerClient(serverID: name, connector: connector)) { throw ClientError.noDaemon }
        }
    }

    /// Tabs A, devbox's D and B, in that order, with A selected. A was
    /// active last on This Mac, and D before everything.
    private func model(collapsed: Set<String> = []) throws -> SessionWindowModel {
        let servers = directory()
        let model = SessionWindowModel(id: UUID(), servers: servers, sessions: [id("A"), id("D", on: "devbox"), id("B")],
                                       selected: id("A"), collapsed: collapsed)
        servers.local.catalog.recordCreated(entry("B", day: 2))
        servers.local.catalog.recordCreated(entry("A", day: 3))
        try #require(servers.connection(named: "devbox")).catalog.recordCreated(entry("D", day: 4))
        return model
    }

    private func sessions(_ tabs: [SessionTab]) -> [String] {
        tabs.map { SessionWindowModel.treeKey($0.identity) }
    }

    @Test func everyKnownServerHasASectionInTheServersOrderAndFamiliesStayTogether() {
        let entries = [entry("A", day: 1), entry("A1", parent: "A", day: 1), entry("B", day: 1),
                       entry("devbox/D", day: 1), entry("gone/G", day: 1)]
        let rows = SessionSidebarInventory.rows(entries, order: ["devbox/D", "A", "A1", "gone/G", "B"])
        let sections = SessionSidebarInventory.sections(rows, id: \.id, servers: ["local", "devbox", "studio"])
        // studio has no sessions and keeps its place; a server the app
        // doesn't know follows the ones it does.
        #expect(sections.map(\.server) == ["local", "devbox", "studio", "gone"])
        #expect(sections.map { $0.rows.map(\.id) } == [["A", "A1", "B"], ["devbox/D"], [], ["gone/G"]])
        #expect(sections[0].rows.map(\.depth) == [0, 1, 0])
        // A folded server's rows aren't shown.
        #expect(SessionSidebarInventory.grouped(rows, id: \.id, servers: ["local", "devbox", "studio"], collapsed: ["devbox/"])
            .map(\.id) == ["A", "A1", "B", "gone/G"])
    }

    @Test func aFoldedServersKeyIsNoSessionsKey() {
        #expect(SessionSidebarInventory.serverKey("devbox") == "devbox/")
        #expect(SessionSidebarInventory.serverKey("local") == "local/")
        #expect(SessionSidebarInventory.server(folded: "devbox/") == "devbox")
        #expect(SessionSidebarInventory.server(folded: "local/") == "local")
        #expect(SessionSidebarInventory.server(folded: "A") == nil)
        #expect(SessionSidebarInventory.server(folded: "devbox/D") == nil)
        #expect(SessionSidebarInventory.server(folded: "/") == nil)
    }

    @Test func numbersAndNextPreviousRunThroughTheServersTopToBottom() throws {
        let model = try model()
        #expect(model.groupsByServer)
        // Before the sidebar has listed anything, and after.
        #expect(sessions(model.navigableTabs(.side)) == ["A", "B", "devbox/D"])
        model.rememberSidebarOrder(model.sidebarKeys(model.sidebarEntries))
        #expect(sessions(model.navigableTabs(.side)) == ["A", "B", "devbox/D"])
        let numbers = model.shortcutNumbers(.side)
        #expect(sessions(model.tabs.sorted { numbers.tabs[$0.id]! < numbers.tabs[$1.id]! }) == ["A", "B", "devbox/D"])
        // Top tabs keep the order the user arranged.
        #expect(sessions(model.navigableTabs(.top)) == ["A", "devbox/D", "B"])
    }

    @Test func aFoldedServersTabsAreSkippedUntilOneIsSelected() throws {
        let model = try model()
        model.rememberSidebarOrder(model.sidebarKeys(model.sidebarEntries))
        model.toggleServerFolded("devbox")
        #expect(model.isServerFolded("devbox"))
        #expect(sessions(model.navigableTabs(.side)) == ["A", "B"])
        #expect(model.shortcutNumbers(.side).tabs.count == 2)
        // Selecting its tab another way, as by the palette, unfolds it.
        model.select(try #require(model.tab(for: id("D", on: "devbox"))))
        #expect(!model.isServerFolded("devbox"))
        #expect(sessions(model.navigableTabs(.side)) == ["A", "B", "devbox/D"])
    }

    @Test func nextAndPreviousStepOutOfAFoldedSelectedServer() throws {
        let model = try model()
        model.rememberSidebarOrder(model.sidebarKeys(model.sidebarEntries))
        let d = try #require(model.tab(for: id("D", on: "devbox")))
        model.select(d)
        // Folding the selected tab's server hides it; next and previous
        // move to the nearest tab still shown, without unfolding it.
        model.toggleServerFolded("devbox")
        model.selectAdjacent(-1, in: .side)
        #expect(sessions([model.selectedTab]) == ["B"])
        #expect(model.isServerFolded("devbox"))
        model.select(d)
        model.toggleServerFolded("devbox")
        model.selectAdjacent(1, in: .side)
        #expect(sessions([model.selectedTab]) == ["A"])
    }

    @Test func aFoldedServerIsKeptWhileTheAppKnowsIt() throws {
        let model = try model(collapsed: ["devbox/", "gone/"])
        model.close(try #require(model.tab(for: id("B"))), from: .side)
        #expect(model.collapsed == ["devbox/"])
        // It follows the server to a new name.
        model.serverRenamed(from: "devbox", to: "box")
        #expect(model.collapsed == ["box/"])
    }

    @Test func withOneServerNothingIsGroupedOrFolded() {
        let model = SessionWindowModel(id: UUID(), sessions: [id("A"), id("B")], collapsed: ["local/"])
        #expect(!model.groupsByServer)
        #expect(sessions(model.navigableTabs(.side)) == ["A", "B"])
    }

    @Test func topPlusStaysForOneServer() {
        let model = SessionWindowModel(id: UUID(), servers: .inert())
        #expect(SessionSidebarChrome(model: model).showsNewTab)
    }

    @Test func groupedSidebarOnlyShowsTheTopPlusInHiddenChrome() {
        let model = SessionWindowModel(id: UUID(), servers: directory())
        let chrome = SessionSidebarChrome(model: model)
        #expect(!chrome.showsNewTab)

        model.setSidebarHidden(true)
        #expect(chrome.showsNewTab)
        model.sidebarPeek.command(held: true)
        #expect(model.sidebarPeek.showing)
        #expect(chrome.showsNewTab)

        model.setSidebarHidden(false)
        #expect(!chrome.showsNewTab)
    }

    @Test func draggingInTheSidebarRegroupsTheTopTabsByServer() throws {
        let model = try model()
        model.rememberSidebarOrder(model.sidebarKeys(model.sidebarEntries))
        model.moveSidebarFamily("B", beside: "A", after: false)
        #expect(sessions(model.navigableTabs(.side)) == ["B", "A", "devbox/D"])
        #expect(sessions(model.tabs) == ["B", "A", "devbox/D"])
    }

    @Test func aDraggedFamilyStaysInItsServersSection() {
        // This Mac's A and B, then devbox's D and E, each row 30 pt tall.
        let entries = [entry("A", day: 1), entry("B", day: 1), entry("devbox/D", day: 1), entry("devbox/E", day: 1)]
        let rows = SessionSidebarInventory.rows(entries, order: ["A", "B", "devbox/D", "devbox/E"])
        let drag = SessionTreeDrag()
        for (index, row) in rows.enumerated() {
            drag.frames[row.id] = CGRect(x: 0, y: CGFloat(index) * 30, width: 200, height: 30)
        }
        // Over This Mac's rows, devbox's E lands first in its own section.
        #expect(drag.resolve("devbox/E", y: 10, rows: rows) == .init(id: "devbox/D", after: false))
        // Over devbox's rows, This Mac's A lands last in its own.
        #expect(drag.resolve("A", y: 100, rows: rows) == .init(id: "B", after: true))
        #expect(drag.resolve("A", y: 50, rows: rows) == .init(id: "B", after: true))
    }

    @Test func launcherLeadsItsOwnServerAndFollowsThePicker() throws {
        let model = try model(collapsed: ["devbox/", "studio/"])
        model.newSession(on: "devbox")
        let launcher = model.selectedTab
        #expect(sessions(model.navigableTabs(.side)) == ["A", "B", "devbox/", "devbox/D"])
        model.rememberSidebarOrder(model.sidebarKeys(model.sidebarEntries))
        #expect(model.shortcutNumbers(.side).tabs[launcher.id] == 3)
        let top = model.tabs.map(\.id)
        model.point(launcher, at: "studio")
        #expect(sessions(model.navigableTabs(.side)) == ["A", "B", "devbox/D", "studio/"])
        #expect(model.shortcutNumbers(.side).tabs[launcher.id] == 4)
        #expect(model.navigableTabs(.top).map(\.id) == top)
        model.toggleServerFolded("studio")
        #expect(sessions(model.navigableTabs(.side)) == ["A", "B", "devbox/D"])
        model.selectAdjacent(1, in: .side)
        #expect(model.selectedTab.identity == id("A"))
        model.openLauncher()
        #expect(model.selectedTab === launcher)
        #expect(model.shortcutNumbers(.side).tabs[launcher.id] == 4)
    }

    @Test func foldingTheSelectedLauncherLeavesOneTabToStepTo() {
        let model = SessionWindowModel(id: UUID(), servers: directory(), sessions: [id("A")])
        model.newSession(on: "devbox")
        model.toggleServerFolded("devbox")
        #expect(model.canSelectAdjacent(in: .side))
        model.selectAdjacent(-1, in: .side)
        #expect(model.selectedTab.identity == id("A"))
        #expect(!model.canSelectAdjacent(in: .side))
        #expect(model.canSelectAdjacent(in: .top))
    }

    @Test func singleServerLauncherLeadsWithoutEnteringTheSavedOrder() {
        let model = SessionWindowModel(id: UUID(), sessions: [id("A"), id("B")])
        model.openLauncher()
        #expect(sessions(model.navigableTabs(.side)) == ["", "A", "B"])
        model.rememberSidebarOrder(model.sidebarKeys(model.sidebarEntries))
        #expect(model.sidebarOrder == ["A", "B"])
        #expect(sessions(model.familyOrder) == ["", "A", "B"])
        model.moveSidebarFamily("B", beside: "A", after: false)
        #expect(sessions(model.tabs) == ["", "B", "A"])
        #expect(model.sidebarOrder == ["B", "A"])
    }

    @Test func plusOnAServerOpensTheLauncherThere() throws {
        let model = try model()
        model.newSession(on: "devbox")
        let launcher = model.selectedTab
        #expect(launcher.isLauncher)
        #expect(launcher.identity.server == "devbox")
        #expect(model.servers.launcherServer == "devbox")
        // devbox can't be reached, so the launcher shows what it needs
        // rather than the new session form.
        #expect(model.creatingIn == nil)
        // An open launcher is pointed at the server, not duplicated.
        model.select(try #require(model.tab(for: id("A"))))
        model.newSession(on: "studio")
        #expect(model.selectedTab === launcher)
        #expect(launcher.identity.server == "studio")
        #expect(model.tabs.filter(\.isLauncher).count == 1)
    }
}
