import AppKit
import Testing
@testable import Kit

@MainActor private func id(_ session: String) -> SessionIdentity {
    SessionIdentity(server: SessionWindowModel.defaultServer, session: session)
}

/// The sidebar's drag logic, apart from the synthetic mouse events
/// `SessionSidebarDragTests` sends: where a pointer over a scrolled list lands
/// a drop, and what moving a family does to the order.
@MainActor struct SessionSidebarDragLogicTests {
    /// Sixteen sessions, shown as rows 32 points tall.
    private func model() -> SessionWindowModel {
        let sessions = (0..<16).map { "s\($0)" }
        let model = SessionWindowModel(id: UUID(), sessions: sessions.map { id($0) }, selected: id("s0"))
        for session in sessions.reversed() {
            model.servers.local.catalog.recordCreated(SessionExcerpt(id: session, title: "Session \(session)", parentSessionID: nil,
                                                                     sourceTitle: "", model: "m", thinking: "high", workspace: "",
                                                                     date: "", messages: []))
        }
        return model
    }

    private func keys(_ model: SessionWindowModel) -> [String] { model.sidebarKeys(model.sidebarEntries) }

    /// The row key of a session, as the tree names it.
    private func key(_ model: SessionWindowModel, _ session: String) -> String {
        keys(model).first { SessionWindowModel.identity(treeKey: $0).session == session }!
    }

    private func visibleRows(_ model: SessionWindowModel) -> [SessionSidebarInventory.Tree.Row] {
        SessionSidebarInventory.rows(model.sidebarEntries, order: keys(model))
    }

    private func order(_ model: SessionWindowModel) -> [String] {
        keys(model).map { SessionWindowModel.identity(treeKey: $0).session }
    }

    /// A drag over the list scrolled to its end: 16 rows of 32 points in a
    /// viewport from 254 to 512.
    private func scrolledDrag(_ model: SessionWindowModel) -> SessionTreeDrag {
        let drag = SessionTreeDrag()
        for (index, row) in visibleRows(model).enumerated() {
            drag.frames[row.id] = CGRect(x: 0, y: CGFloat(index) * 32, width: 248, height: 32)
        }
        drag.viewport = .init(visible: CGRect(x: 0, y: 254, width: 248, height: 258), contentHeight: 512)
        return drag
    }

    @Test func droppingInTheGapInsertsBetweenThoseRows() throws {
        let model = model()
        let rows = visibleRows(model)
        let drag = SessionTreeDrag()
        for (index, row) in rows.enumerated() {
            drag.frames[row.id] = CGRect(x: 0, y: CGFloat(index) * 29, width: 248, height: 28)
        }
        let target = try #require(drag.resolve(rows[3].id, y: 28.5, rows: rows))
        #expect(drag.marker(for: target, rows: rows)?.y == 28.5)
        model.moveSidebarFamily(rows[3].id, beside: target.id, after: target.after)
        #expect(order(model).prefix(4) == ["s0", "s3", "s1", "s2"])
    }

    @Test func theLastRowIsHitAtTheBottomEdgeOfAScrolledList() {
        let model = model()
        let drag = scrolledDrag(model)
        // Scrolled to its end, the list's last 32 points are the last row.
        #expect(drag.row(at: 496, in: visibleRows(model)) == key(model, "s15"))
    }

    @Test func aDragFromTheLastRowTargetsTheRowAbove() {
        let model = model()
        let rows = visibleRows(model)
        let drag = scrolledDrag(model)
        // Up from the last row's middle into the row above, whose middle is 464.
        drag.changed(from: 496, to: 464, rows: rows)
        let end = drag.end(y: 464, rows: rows)
        #expect(end?.0 == key(model, "s15"))
        #expect(end?.1 == .init(id: key(model, "s14"), after: false))
    }

    @Test func aDragFromTheLastRowCannotTargetItself() {
        let model = model()
        let rows = visibleRows(model)
        let drag = scrolledDrag(model)
        // Down past the list's end stays over the last row, which is the one
        // being dragged: no target.
        drag.changed(from: 496, to: 520, rows: rows)
        #expect(drag.end(y: 520, rows: rows) == nil)
    }

    @Test func movingTheLastRowBeforeARowReordersIt() {
        let model = model()
        model.moveSidebarFamily(key(model, "s15"), beside: key(model, "s14"), after: false)
        #expect(order(model).suffix(3) == ["s13", "s15", "s14"])
    }
}
