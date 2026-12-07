import Foundation

/// Projects saved sessions and the window's still-opening tabs into the
/// shared family tree, without attaching any catalog-only session.
@MainActor enum SessionSidebarInventory {
    static func entries(_ servers: [ServerConnection], tabs: [SessionTab]) -> [SessionExcerpt] {
        var entries: [String: SessionExcerpt] = [:]
        for server in servers {
            for session in server.catalog.sessions {
                let entry = keyed(session, server: server.name)
                entries[entry.id] = entry
            }
        }
        for tab in tabs where !tab.isLauncher {
            let key = SessionWindowModel.treeKey(tab.identity)
            if var entry = entries[key] {
                entry.title = tab.title
                entries[key] = entry
            } else {
                let session = tab.session ?? SessionExcerpt(id: tab.identity.session, title: tab.title,
                    parentSessionID: tab.parentSessionID, sourceTitle: "", model: "", thinking: "",
                    workspace: tab.directory, date: "", messages: [])
                entries[key] = keyed(session, server: tab.identity.server)
            }
        }
        return Array(entries.values)
    }

    typealias Tree = SessionTree<SessionExcerpt>

    static func orderedKeys(_ entries: [SessionExcerpt], keeping order: [String], tabs: [SessionTab]) -> [String] {
        var seen = Set<String>()
        let open = tabs.filter { !$0.isLauncher }.map { SessionWindowModel.treeKey($0.identity) }
        return (order + open + SessionLauncher.recent(entries).map(\.id)).filter { seen.insert($0).inserted }
    }

    static func rows(_ entries: [SessionExcerpt], order: [String], collapsed: Set<String> = []) -> [Tree.Row] {
        let keyed = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        return Tree.rows(order.compactMap { keyed[$0] }, session: \.id, parent: \.parentSessionID,
                         catalog: { _ in nil }, collapsed: collapsed)
    }

    /// `order` with the open sessions rearranged into `open`'s order, as
    /// after a top tab moves. An open session `order` lacks, such as one
    /// opened while the sidebar was hidden, goes beside its neighbours in
    /// `open` first, so it lands where the tab was put rather than last.
    static func reordering(_ order: [String], open: [String]) -> [String] {
        var order = order
        for (index, key) in open.enumerated() where !order.contains(key) {
            if let before = open[..<index].last(where: order.contains), let at = order.firstIndex(of: before) {
                order.insert(key, at: at + 1)
            } else if let after = open[(index + 1)...].first(where: order.contains), let at = order.firstIndex(of: after) {
                order.insert(key, at: at)
            } else {
                order.append(key)
            }
        }
        let moving = Set(open)
        var next = open.makeIterator()
        return order.map { moving.contains($0) ? next.next() ?? $0 : $0 }
    }

    private static func keyed(_ session: SessionExcerpt, server: String) -> SessionExcerpt {
        var entry = session
        entry.id = SessionWindowModel.treeKey(SessionIdentity(server: server, session: session.id))
        entry.parentSessionID = session.parentSessionID.map {
            SessionWindowModel.treeKey(SessionIdentity(server: server, session: $0))
        }
        return entry
    }
}
