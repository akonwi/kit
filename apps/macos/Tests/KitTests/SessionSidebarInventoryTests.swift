import Foundation
import Testing
@testable import Kit

@MainActor struct SessionSidebarInventoryTests {
    private func entry(_ id: String, parent: String? = nil, day: Int, path: String = "kit") -> SessionExcerpt {
        SessionExcerpt(id: id, title: id, parentSessionID: parent, sourceTitle: "", model: "", thinking: "",
                       workspace: path, date: "2026-01-0\(day)T00:00:00Z", messages: [])
    }

    @Test func savedChildrenAreListedWithoutOpeningTabsAndStayAfterClose() {
        let model = SessionWindowModel(id: UUID())
        let connection = model.servers.local
        for session in [entry("Parent", day: 1), entry("Child", parent: "Parent", day: 4, path: "/code/renderer"),
                        entry("Other", day: 3), entry("Waiting", day: 2)] {
            connection.catalog.recordCreated(session)
        }
        func entries() -> [SessionExcerpt] {
            SessionSidebarInventory.entries([connection], tabs: model.tabs)
        }
        let picker = SessionPicker()
        let rows = picker.rows(entries(), activity: ["Waiting": .awaitingResponse])
        #expect(rows.map(\.id) == ["Parent", "Child", "Other", "Waiting"])
        #expect(rows.map(\.depth) == [0, 1, 0, 0])
        #expect(rows.last?.status == .awaitingResponse)
        #expect(model.tabs.count == 1 && model.selectedTab.isLauncher)
        let child = model.open(SessionIdentity(server: connection.name, session: "Child"))
        #expect(entries().count == 4)
        model.close(child, from: .side)
        #expect(picker.rows(entries()).map(\.id) == ["Parent", "Child", "Other", "Waiting"])
    }

    @Test func activityDoesNotReorderAndDraggingMovesWholeFamilies() throws {
        let model = SessionWindowModel(id: UUID())
        let catalog = model.servers.local.catalog
        for session in [entry("Parent", day: 4), entry("Child", parent: "Parent", day: 3), entry("Other", day: 2)] {
            catalog.recordCreated(session)
        }
        func rows(_ window: SessionWindowModel) -> [String] {
            let entries = window.sidebarEntries
            return SessionSidebarInventory.rows(entries, order: window.sidebarKeys(entries)).map(\.id)
        }
        model.rememberSidebarOrder(model.sidebarKeys(model.sidebarEntries))
        #expect(rows(model) == ["Parent", "Child", "Other"])
        catalog.recordCreated(entry("Other", day: 7))
        catalog.recordCreated(entry("New", day: 8))
        #expect(rows(model) == ["Parent", "Child", "Other", "New"])
        let selected = model.open(SessionIdentity(server: model.servers.local.name, session: "Child"))
        model.moveSidebarFamily("Parent", beside: "Other", after: true)
        #expect(rows(model) == ["Other", "Parent", "Child", "New"])
        #expect(model.selectedTabID == selected.id)
        model.moveSidebarFamily("Child", beside: "Other", after: true)
        #expect(rows(model) == ["Other", "Parent", "Child", "New"])

        let saved = WindowRestorationStore.Window(id: model.id, sessions: model.sessions,
                                                  selected: model.selectedSession, sidebarOrder: model.sidebarOrder)
        let restored = try JSONDecoder().decode(WindowRestorationStore.Window.self, from: JSONEncoder().encode(saved))
        let reopened = SessionWindowModel(id: restored.id, servers: model.servers, sessions: restored.sessions,
                                          selected: restored.selected, sidebarOrder: restored.sidebarOrder)
        #expect(rows(reopened) == ["Other", "Parent", "Child", "New"])
    }

    @Test func movingATopTabRearrangesOnlyOpenSessionsInTheSidebarOrder() {
        // Saved sessions keep their places; open ones take the tabs' order.
        #expect(SessionSidebarInventory.reordering(["A", "x", "B", "y"], open: ["B", "A"]) == ["B", "x", "A", "y"])
        // An open session the order lacks lands beside its neighbouring tab.
        #expect(SessionSidebarInventory.reordering(["A", "x", "B", "y"], open: ["C", "A", "B"]) == ["C", "A", "x", "B", "y"])
        #expect(SessionSidebarInventory.reordering(["A", "x", "B", "y"], open: ["A", "C", "B"]) == ["A", "C", "x", "B", "y"])
        #expect(SessionSidebarInventory.reordering(["x"], open: ["C"]) == ["x", "C"])
    }

    @Test func aTabOpenedWhileTheSidebarWasHiddenKeepsItsTopTabMove() {
        let server = SessionWindowModel.defaultServer
        let model = SessionWindowModel(id: UUID(), sessions: ["A", "B"].map { SessionIdentity(server: server, session: $0) })
        for session in [entry("A", day: 3), entry("B", day: 2), entry("x", day: 1), entry("C", day: 4)] {
            model.servers.local.catalog.recordCreated(session)
        }
        model.rememberSidebarOrder(["A", "B", "x"])
        // Opened under Top Tabs, so the sidebar never listed it, then dragged first.
        let c = model.open(SessionIdentity(server: server, session: "C"))
        model.move(c, toGap: 0)
        #expect(model.tabs.map(\.identity.session) == ["C", "A", "B"])
        #expect(model.sidebarOrder == ["C", "A", "B", "x"])
        #expect(model.familyOrder.map(\.identity.session) == ["C", "A", "B"])
    }

    @Test func selectingATabUnfoldsEveryListedAncestor() {
        let server = SessionWindowModel.defaultServer
        let model = SessionWindowModel(id: UUID(), sessions: ["X", "C"].map { SessionIdentity(server: server, session: $0) },
                                       selected: SessionIdentity(server: server, session: "X"), collapsed: ["G", "P"])
        // C's parent and grandparent have no tabs; both are listed and folded.
        for session in [entry("G", day: 1), entry("P", parent: "G", day: 2), entry("C", parent: "P", day: 3), entry("X", day: 4)] {
            model.servers.local.catalog.recordCreated(session)
        }
        let c = model.tab(for: SessionIdentity(server: server, session: "C"))!
        model.select(c)
        #expect(model.collapsed.isEmpty)
    }

    @Test func closingATabKeepsFoldedFamiliesWithoutTabs() async throws {
        let server = SessionWindowModel.defaultServer
        let catalog = [entry("Q", day: 1), entry("Q1", parent: "Q", day: 2), entry("A", day: 3), entry("B", day: 4)]
        let servers = ServerDirectory(home: URL(fileURLWithPath: "/tmp/kit-home"), saved: { [] }) { name, connector in
            ServerConnection(client: ServerClient(serverID: name, connector: connector),
                             catalogClient: FixtureClient(fixture: Fixture(sessions: catalog))) { throw ClientError.noDaemon }
        }
        let model = SessionWindowModel(id: UUID(), servers: servers,
                                       sessions: ["A", "B"].map { SessionIdentity(server: server, session: $0) },
                                       collapsed: ["Q", "Gone"])
        await model.servers.local.catalog.load()
        try #require(model.servers.local.catalog.loaded)
        model.close(model.tab(for: SessionIdentity(server: server, session: "B"))!, from: .side)
        // Q's family is listed without tabs; Gone is in no loaded catalog.
        #expect(model.collapsed == ["Q"])
    }

    @Test func closingATabBeforeTheCatalogLoadsKeepsEveryFoldedFamily() {
        let server = SessionWindowModel.defaultServer
        let model = SessionWindowModel(id: UUID(), sessions: ["A", "B"].map { SessionIdentity(server: server, session: $0) },
                                       collapsed: ["NotListedYet"])
        model.close(model.tab(for: SessionIdentity(server: server, session: "B"))!, from: .side)
        #expect(model.collapsed == ["NotListedYet"])
    }

    @Test func finishedSessionsAreShownAndReadOnTheirRowAndTheirFoldedParent() {
        let finished = SessionSidebarMarker(status: .idle, finished: true)
        // A finished session shows the check and reads Finished.
        #expect(SessionSidebarMarker.shown(status: .idle, finished: true, hidden: nil) == finished)
        #expect(SessionSidebarMarker.accessibilityValue(openState: "Open", status: .idle, finished: true,
                                                        secondary: nil, hidden: nil) == "Open, Finished")
        // A folded parent shows and reads the finished child it hides.
        #expect(SessionSidebarMarker.shown(status: .idle, finished: false, hidden: finished) == finished)
        #expect(SessionSidebarMarker.accessibilityValue(openState: nil, status: .idle, finished: false,
                                                        secondary: "devbox", hidden: finished) == "devbox, Child session: Finished")
        // The session's own activity comes first.
        #expect(SessionSidebarMarker.shown(status: .running, finished: false, hidden: finished)
                == SessionSidebarMarker(status: .running, finished: false))
        #expect(SessionSidebarMarker.shown(status: .idle, finished: false, hidden: nil) == nil)
    }

    @Test func aDragTargetsOnlyTheDraggedRowsSiblingFamilies() {
        // A (A1 (A11), A2), B (B1), C, each row 30 pt tall in that order.
        let entries = [entry("A", day: 1), entry("A1", parent: "A", day: 1), entry("A11", parent: "A1", day: 1),
                       entry("A2", parent: "A", day: 1), entry("B", day: 1), entry("B1", parent: "B", day: 1), entry("C", day: 1)]
        let rows = SessionSidebarInventory.rows(entries, order: ["A", "A1", "A11", "A2", "B", "B1", "C"])
        #expect(rows.map(\.id) == ["A", "A1", "A11", "A2", "B", "B1", "C"])
        let drag = SessionTreeDrag()
        let layout = drag.layout(for: rows)
        #expect(layout.parent == [nil, 0, 1, 0, nil, 4, nil])
        #expect(layout.end == [4, 3, 3, 4, 6, 6, 7])
        #expect(layout.children[nil] == [0, 4, 6])
        for (index, row) in rows.enumerated() {
            drag.frames[row.id] = CGRect(x: 0, y: CGFloat(index) * 30, width: 200, height: 30)
        }
        // A top-level family lands beside top-level families, whole.
        #expect(drag.resolve("C", y: 10, rows: rows) == .init(id: "A", after: false))
        #expect(drag.resolve("C", y: 170, rows: rows) == .init(id: "B", after: true))
        // A child stays among its siblings, even under the pointer elsewhere.
        #expect(drag.resolve("A2", y: 40, rows: rows) == .init(id: "A1", after: false))
        #expect(drag.resolve("A2", y: 200, rows: rows) == nil)
        // The family under the pointer spans its descendants.
        #expect(drag.family(in: rows) == [])
        #expect(drag.marker(for: .init(id: "A", after: true), rows: rows) == CGPoint(x: 0, y: 121))

        // Once the rows change, as after a drop, targets follow the new list.
        let moved = SessionSidebarInventory.rows(entries, order: ["C", "B", "B1", "A", "A2", "A1", "A11"])
        #expect(moved.map(\.id) == ["C", "B", "B1", "A", "A2", "A1", "A11"])
        #expect(drag.layout(for: moved).parent == [nil, nil, 1, nil, 3, 3, 5])
        for (index, row) in moved.enumerated() {
            drag.frames[row.id] = CGRect(x: 0, y: CGFloat(index) * 30, width: 200, height: 30)
        }
        #expect(drag.resolve("A2", y: 200, rows: moved) == .init(id: "A1", after: true))
        #expect(drag.resolve("C", y: 100, rows: moved) == .init(id: "A", after: false))
    }

    @Test func aDragTheSidebarLosesStopsScrollingAndLetsTheNextOneStart() async throws {
        let rows = SessionSidebarInventory.rows([entry("A", day: 1), entry("B", day: 1)], order: ["A", "B"])
        let drag = SessionTreeDrag()
        for (index, row) in rows.enumerated() {
            drag.frames[row.id] = CGRect(x: 0, y: CGFloat(index) * 30, width: 200, height: 30)
        }
        var scrolled: [CGFloat] = []
        drag.scroll = { scrolled.append($0) }
        drag.viewport = .init(visible: CGRect(x: 0, y: 0, width: 200, height: 100), contentHeight: 1000)
        // Held at the bottom edge, the list scrolls.
        drag.changed(from: 10, to: 95, rows: rows)
        #expect(drag.id == "A")
        try await eventually { !scrolled.isEmpty }
        drag.abandon()
        #expect(!drag.scrolling)
        #expect(drag.id == nil)
        let count = scrolled.count
        try await Task.sleep(for: .milliseconds(60))
        #expect(scrolled.count == count)
        // The next drag moves the row it starts on.
        drag.changed(from: 10, to: 20, rows: rows)
        #expect(drag.id == "A")
        _ = drag.end(y: 20, rows: rows)
        drag.viewport = .init(visible: CGRect(x: 0, y: 0, width: 200, height: 100), contentHeight: 1000)
        drag.changed(from: 40, to: 45, rows: rows)
        #expect(drag.id == "B")
    }

    @Test func draggingNearAnEdgeScrollsTowardIt() {
        let visible = CGRect(x: 0, y: 100, width: 200, height: 300)
        #expect(SessionTreeDrag.autoscrollStep(y: 250, visible: visible, from: 250) == 0)
        #expect(SessionTreeDrag.autoscrollStep(y: 114, visible: visible, from: 250) == -7)
        #expect(SessionTreeDrag.autoscrollStep(y: 40, visible: visible, from: 250) == -14)
        #expect(SessionTreeDrag.autoscrollStep(y: 386, visible: visible, from: 250) == 7)
        #expect(SessionTreeDrag.autoscrollStep(y: 500, visible: visible, from: 250) == 14)
        // A drag that starts near the bottom edge scrolls down only once it
        // has moved down, and never while it's moving up; likewise at the top.
        #expect(SessionTreeDrag.autoscrollStep(y: 386, visible: visible, from: 390) == 0)
        #expect(SessionTreeDrag.autoscrollStep(y: 386, visible: visible, from: 380) == 7)
        #expect(SessionTreeDrag.autoscrollStep(y: 114, visible: visible, from: 110) == 0)
        #expect(SessionTreeDrag.autoscrollStep(y: 114, visible: visible, from: 120) == -7)
    }

    @Test func theDropLineStaysInsideTheList() {
        #expect(SessionTreeDropMarker.lineTop(-1, height: 300) == 0)
        #expect(SessionTreeDropMarker.lineTop(150, height: 300) == 149)
        #expect(SessionTreeDropMarker.lineTop(301, height: 300) == 298)
    }

    @Test func theListFadesOnlyEdgesWithRowsBeyondThem() {
        let height: CGFloat = 600
        #expect(ListOverflow(visible: CGRect(x: 0, y: 0, width: 200, height: 300), contentHeight: height)
                == ListOverflow(hiddenAbove: false, hiddenBelow: true))
        #expect(ListOverflow(visible: CGRect(x: 0, y: 150, width: 200, height: 300), contentHeight: height)
                == ListOverflow(hiddenAbove: true, hiddenBelow: true))
        #expect(ListOverflow(visible: CGRect(x: 0, y: 300, width: 200, height: 300), contentHeight: height)
                == ListOverflow(hiddenAbove: true, hiddenBelow: false))
        #expect(ListOverflow(visible: CGRect(x: 0, y: 0, width: 200, height: 300), contentHeight: 200)
                == ListOverflow(hiddenAbove: false, hiddenBelow: false))
    }

    @Test func restoredTabsDoNotDisappearBeforeTheCatalogLoads() {
        let id = SessionIdentity(server: SessionWindowModel.defaultServer, session: "pending")
        let model = SessionWindowModel(id: UUID(), sessions: [id], titles: [id: "Saved title"])
        let rows = SessionPicker().rows(SessionSidebarInventory.entries([], tabs: model.tabs))
        #expect(rows.map(\.id) == ["pending"])
        #expect(rows.map(\.session.title) == ["Saved title"])
    }
}
