import CoreGraphics
import Foundation
import KitMermaid

/// How long a graphical layout may take before it gives up and the diagram
/// shows its source (ADR 0092). Layout checks it between passes, so the
/// worst case on any thread stays bounded.
public struct LayoutBudget: Sendable {
    let deadline: ContinuousClock.Instant

    /// The default limit: far beyond any diagram within the parsers' limits,
    /// short enough that a pathological one can't stall the app.
    public static let standard: Duration = .milliseconds(50)

    public init(_ limit: Duration = LayoutBudget.standard) {
        deadline = ContinuousClock.now + limit
    }

    /// Why a layout that ran out of time wasn't drawn.
    static let overrun = NotDrawn(reason: "the diagram took too long to lay out")

    func check() throws {
        if ContinuousClock.now > deadline { throw Self.overrun }
    }
}

/// A layered drawing of a directed graph, in points. It works in its own
/// terms: layers stack down along the flow (`y`) and the members of a layer
/// spread across it (`x`). The caller sizes nodes for the diagram's
/// direction and maps the result onto the drawing.
///
/// Edges that close a loop are turned around; layers come from the longest
/// path from a source, with sources moved down beside their successors; an
/// edge passes through a placeholder in each layer between its ends, and its
/// text is a placeholder of its own size so nothing is drawn over it. The
/// layers are interleaved with layers of placeholders only, so every edge's
/// text has a place between its ends. Crossings are reduced by sweeping
/// neighbors' mean positions; positions across come from repeatedly placing
/// each layer as near its neighbors as spacing allows, weighting long edges
/// so they run straight.
///
/// Nodes may be held in clusters, which nest: each is laid out in the same
/// ranks as everything else, its members side by side in every rank it
/// spans, between a border on either side, and a frame drawn around them.
/// A cluster spans from a first rank above everything it holds to a last
/// below, and an edge reaching into it from outside comes from above its
/// first rank, or leaves below its last, wherever the order of its ends
/// allows.
enum LayeredLayout {
    enum End { case upstream, downstream }

    struct Node {
        struct OpenEndRoom {
            var beside: CGFloat
            var near: CGFloat
            var along: CGFloat
        }

        /// The node's extent along the flow and across it.
        var along: CGFloat
        var across: CGFloat
        /// Room kept past its far side across the flow, such as for a loop
        /// on itself or a note after it, and past its near side, such as
        /// for a note before it.
        var beside: CGFloat = 0
        var near: CGFloat = 0
        /// The extent along the flow of what is kept beside it, centered on
        /// it, when that is more than its own: its rank is made that thick.
        var besideAlong: CGFloat = 0
        /// Alternate decorations when a side along the flow has no port.
        var openEndRoom: OpenEndRoom? = nil
        /// The outline its edges meet.
        var outline = Outline.box
        /// The innermost cluster holding it, if any.
        var cluster: Int?
    }

    /// Nodes and clusters framed together.
    struct Cluster {
        /// The cluster holding it, which comes before it, if any.
        var parent: Int?
        /// Space between its frame and what it holds.
        var padding: CGFloat
        /// Its title's extent, across the flow then along it, kept first in
        /// the rank after its first or, `titleAtEnd`, before its last; none
        /// for no title, or for one drawn in a band.
        var title: CGSize?
        var titleAtEnd = false
        /// Room kept inside its frame's near side across the flow, for a
        /// title drawn there, and the least its frame runs along the flow.
        var band: CGFloat = 0
        var length: CGFloat = 0
        /// Room kept past its frame's far side across the flow, such as for
        /// a loop on it.
        var beside: CGFloat = 0
    }

    /// A node's outline in layout's terms, which edges leave and enter it
    /// on: its near and far sides face along the flow, its other two sides
    /// across it.
    enum Outline: Equatable {
        case box
        /// An ellipse filling the node, or a circle.
        case ellipse
        /// A rhombus with its corners at the middle of each side.
        case diamond
        /// A box with half circles for ends: its near and far sides
        /// (`alongEnds`), or its sides across the flow.
        case capsule(alongEnds: Bool)
        /// A cylinder whose ends are half ellipses depth deep: its near and
        /// far sides (`alongEnds`), or its sides across the flow.
        case cylinder(depth: CGFloat, alongEnds: Bool)

        /// How far along the flow from the node's center its near or far
        /// side is, offset across the flow from its center. half is half the
        /// node's extent: along the flow, then across it.
        func reachAlong(_ offset: CGFloat, half: CGSize) -> CGFloat {
            let along = half.width, across = half.height, o = abs(offset)
            switch self {
            case .box: return along
            case .ellipse:
                // A circle's reach is found without scaling, so it is exact.
                return along == across ? max(0, along * along - o * o).squareRoot()
                    : along * max(0, 1 - (o / across) * (o / across)).squareRoot()
            case .diamond: return along * max(0, 1 - o / across)
            case .capsule(let alongEnds):
                if alongEnds { return along - across + max(0, across * across - o * o).squareRoot() }
                let flat = across - along
                return o <= flat ? along : max(0, along * along - (o - flat) * (o - flat)).squareRoot()
            case .cylinder(let depth, let alongEnds):
                guard alongEnds else { return along }
                return along - depth + depth * max(0, 1 - (o / across) * (o / across)).squareRoot()
            }
        }

        /// How far across the flow from the node's center its far side
        /// across is, offset along the flow from its center.
        func reachAcross(_ offset: CGFloat, half: CGSize) -> CGFloat {
            let turned: Outline = switch self {
            case .capsule(let alongEnds): .capsule(alongEnds: !alongEnds)
            case .cylinder(let depth, let alongEnds): .cylinder(depth: depth, alongEnds: !alongEnds)
            default: self
            }
            return turned.reachAlong(offset, half: CGSize(width: half.height, height: half.width))
        }

        /// How far apart across the flow the ports on a side may spread,
        /// keeping clear of where the outline turns away.
        func portSpan(along: CGFloat, across: CGFloat) -> CGFloat {
            switch self {
            case .box, .cylinder: max(0, across - 2 * LayeredLayout.portInset)
            case .ellipse: min(along, across) * 0.6
            case .diamond: across * 0.3
            case .capsule(let alongEnds): alongEnds ? across * 0.5 : max(0, across - along)
            }
        }
    }

    struct Edge {
        /// What it leaves and enters: a node, or a cluster past the nodes
        /// (the node count plus the cluster's index), whose frame it then
        /// ends on.
        var from: Int
        var to: Int
        /// Its text's plate: `width` across the flow, `height` along it.
        var label: CGSize?
    }

    struct Placed {
        /// Each node's center.
        var centers: [CGPoint]
        /// Each edge's waypoints from its source's outline to its target's,
        /// in the edge's own direction. Consecutive waypoints are joined by
        /// curves that leave and arrive along the flow.
        var routes: [[CGPoint]]
        /// The center of each edge's text plate.
        var labels: [CGPoint?]
        var size: CGSize
        /// How many pairs of edges cross between neighboring ranks.
        var crossings: Int
        /// The open end used for each node's alternate decorations, if any.
        var openEnds: [Int: End] = [:]
        /// Each cluster's frame.
        var frames: [CGRect] = []
    }

    /// How a drawing is spaced.
    struct Style: Equatable {
        /// Space between neighbors across the flow.
        var nodeGap: CGFloat
        var mixedGap: CGFloat
        var placeholderGap: CGFloat
        /// Whether texts between the same two layers are staggered along
        /// the flow, each in a rank of its own, rather than set side by
        /// side: taller, but as narrow as the widest text.
        var stagger: Bool
        /// How strongly an edge's run through placeholders is kept
        /// straight. Low, its line bends around another edge's text rather
        /// than holding the drawing wide.
        var straightness: CGFloat
        var extraLayerGap: CGFloat = 0

        static let standard = Style(nodeGap: 32, mixedGap: 18, placeholderGap: 12, stagger: false, straightness: 8)
        /// For a narrow column.
        static let compact = Style(nodeGap: 16, mixedGap: 10, placeholderGap: 8, stagger: true, straightness: 1)
    }

    /// The most nodes and placeholders laid out.
    static let maxVertices = 20_000
    /// Space between layers along the flow, before steep runs stretch it.
    static let layerGap: CGFloat = 20
    static let maxLayerGap: CGFloat = 52
    /// Room an edge's ports keep from a box's corners, and between ports.
    static let portInset: CGFloat = 12
    static let portStep: CGFloat = 16
    static let orderSweeps = 8
    /// How many orders of ties ordering starts from, keeping the one that
    /// crosses least. A drawing with clusters always starts from them all;
    /// one without starts once if it has more than `restartLimit` vertices,
    /// so its time stays within the budget.
    static let orderStarts = 4
    static let restartLimit = 2_000
    static let placementPasses = 16
    /// How strongly a cluster's border is kept straight from rank to rank
    /// while positions across are placed: hardly, so a border gives way to
    /// what it holds rather than pressing it out of line. Borders are lined
    /// up afterwards, around what they hold.
    static let borderWeight: CGFloat = 0.1

    private enum Kind { case node, placeholder, border }

    static func place(_ inputNodes: [Node], _ edges: [Edge], clusters: [Cluster] = [], stacks: [[Int]] = [],
                      style: Style = .standard,
                      budget: LayoutBudget) throws -> Placed {
        var nodes = inputNodes
        let n = nodes.count
        guard n > 0 else { return Placed(centers: [], routes: [], labels: [], size: .zero, crossings: 0) }
        let grouped = !clusters.isEmpty
        let clusterCount = clusters.count
        for (index, cluster) in clusters.enumerated() {
            if let parent = cluster.parent, !(0..<index).contains(parent) {
                throw NotDrawn(reason: "the diagram's groups don't nest")
            }
        }
        for node in nodes {
            if let cluster = node.cluster, !clusters.indices.contains(cluster) {
                throw NotDrawn(reason: "the diagram's groups don't nest")
            }
        }
        for edge in edges where !(0..<(n + clusterCount)).contains(edge.from) || !(0..<(n + clusterCount)).contains(edge.to) {
            throw NotDrawn(reason: "an edge joins nothing drawn")
        }
        /// The clusters holding an edge's end, innermost first: a node's, or
        /// a cluster's frame's, itself first.
        func holding(_ end: Int) -> [Int] {
            var result: [Int] = []
            var at = end < n ? nodes[end].cluster : end - n
            while let cluster = at {
                result.append(cluster)
                at = clusters[cluster].parent
            }
            return result
        }
        var directNodes = [[Int]](repeating: [], count: clusterCount)
        var children = [[Int]](repeating: [], count: clusterCount + 1)
        for node in 0..<n { if let cluster = nodes[node].cluster { directNodes[cluster].append(node) } }
        for cluster in 0..<clusterCount { children[clusters[cluster].parent.map { $0 + 1 } ?? 0].append(cluster) }

        // Edges that close a loop are turned around. With clusters, each
        // edge is looked at where it runs: between what holds each of its
        // ends in the innermost cluster holding both, so turned around,
        // edges into and out of a cluster agree with those around it.
        let reversed: [Bool]
        if grouped {
            var items = [[Int]](repeating: [], count: clusterCount + 1)
            for node in 0..<n { items[nodes[node].cluster.map { $0 + 1 } ?? 0].append(node) }
            for cluster in 0..<clusterCount { items[clusters[cluster].parent.map { $0 + 1 } ?? 0].append(n + cluster) }
            var between = [[(edge: Int, from: Int, to: Int)]](repeating: [], count: clusterCount + 1)
            for (index, edge) in edges.enumerated() {
                let a = Array(holding(edge.from).reversed()), b = Array(holding(edge.to).reversed())
                let pathA = edge.from < n ? a : Array(a.dropLast()), pathB = edge.to < n ? b : Array(b.dropLast())
                var common = 0
                while common < min(pathA.count, pathB.count) && pathA[common] == pathB[common] { common += 1 }
                let from = pathA.count > common ? n + pathA[common] : edge.from
                let to = pathB.count > common ? n + pathB[common] : edge.to
                if from == to { throw NotDrawn(reason: "an edge joins a group to what it holds") }
                between[common > 0 ? pathA[common - 1] + 1 : 0].append((index, from, to))
            }
            var back = [Bool](repeating: false, count: edges.count)
            for level in 0...clusterCount where !between[level].isEmpty {
                var local: [Int: Int] = [:]
                for (index, item) in items[level].enumerated() { local[item] = index }
                let found = backEdges(items[level].count, between[level].map { Edge(from: local[$0.from]!, to: local[$0.to]!) })
                for (index, item) in between[level].enumerated() where found[index] { back[item.edge] = true }
            }
            reversed = back
        } else {
            reversed = backEdges(n, edges)
        }
        // Each edge with its ends in the order layout runs it.
        let ends = edges.indices.map { reversed[$0] ? (edges[$0].to, edges[$0].from) : (edges[$0].from, edges[$0].to) }

        // Choose after reversing cycle edges: a reversed transition uses
        // the opposite port from the one its arrow direction would suggest.
        var openEnds: [Int: End] = [:]
        if nodes.contains(where: { $0.openEndRoom != nil }) {
            let upstream = Set(ends.map { $0.1 })
            let downstream = Set(ends.map { $0.0 })
            for index in nodes.indices {
                guard let room = nodes[index].openEndRoom else { continue }
                if !upstream.contains(index) { openEnds[index] = .upstream }
                else if !downstream.contains(index) { openEnds[index] = .downstream }
                else { continue }
                nodes[index].beside = room.beside
                nodes[index].near = room.near
                nodes[index].besideAlong = room.along
            }
        }

        // Layers. With clusters, each has a layer of its own above all it
        // holds and one below, and an edge into it from outside comes from
        // above its first layer, one out of it goes below its last: an edge
        // ending on its frame ends on those layers.
        func top(_ cluster: Int) -> Int { n + 2 * cluster }
        func bottom(_ cluster: Int) -> Int { n + 2 * cluster + 1 }
        /// Each edge's ends among layers, and the clusters holding each end.
        let layerEnds = ends.map { (from, to) in (from < n ? from : bottom(from - n), to < n ? to : top(to - n)) }
        let held = ends.map { (from, to) in (from: holding(from), to: holding(to)) }
        var layer: [Int]
        if grouped {
            var links = layerEnds
            for (index, (from, to)) in layerEnds.enumerated() {
                let fromSet = Set(held[index].from), toSet = Set(held[index].to)
                for cluster in held[index].to where !fromSet.contains(cluster) && top(cluster) != to {
                    links.append((from, top(cluster)))
                }
                for cluster in held[index].from where !toSet.contains(cluster) && bottom(cluster) != from {
                    links.append((bottom(cluster), to))
                }
            }
            for cluster in 0..<clusterCount {
                links.append((top(cluster), bottom(cluster)))
                for node in directNodes[cluster] { links += [(top(cluster), node), (node, bottom(cluster))] }
                if let parent = clusters[cluster].parent {
                    links += [(top(parent), top(cluster)), (bottom(cluster), bottom(parent))]
                }
            }
            let total = n + 2 * clusterCount
            guard acyclic(total, links) else { throw NotDrawn(reason: "the diagram's groups don't nest") }
            // An edge from inside one frame into another ends the first
            // before the second begins, leaving a gap outside both for its
            // text. Edges turned around where they run agree, so this keeps
            // the layers acyclic; were it not to, the gap is left out.
            var gapped = links
            for index in layerEnds.indices {
                let fromSet = Set(held[index].from), toSet = Set(held[index].to)
                guard let leaving = held[index].from.last(where: { !toSet.contains($0) }),
                      let entering = held[index].to.last(where: { !fromSet.contains($0) }) else { continue }
                gapped.append((bottom(leaving), top(entering)))
            }
            if gapped.count > links.count && acyclic(total, gapped) { links = gapped }
            // Stack frame spans in declaration order where possible, or
            // in the order required by paths through the rest of the graph.
            // These are rank constraints, never edges in the drawing.
            for stack in stacks {
                func first(_ item: Int) -> Int { item < n ? item : top(item - n) }
                func last(_ item: Int) -> Int { item < n ? item : bottom(item - n) }
                var successors = [[Int]](repeating: [], count: total)
                for (from, to) in links { successors[from].append(to) }
                var dependencies: [Int: Set<Int>] = [:]
                for item in stack {
                    var reached = Set<Int>()
                    var pending = successors[first(item)]
                    while let next = pending.popLast() {
                        if reached.insert(next).inserted { pending.append(contentsOf: successors[next]) }
                    }
                    for other in stack where other != item && reached.contains(last(other)) {
                        dependencies[other, default: []].insert(item)
                    }
                }
                var remaining = stack
                var ordered: [Int] = []
                while let next = remaining.firstIndex(where: { dependencies[$0, default: []].isEmpty }) {
                    let item = remaining.remove(at: next)
                    ordered.append(item)
                    for other in remaining { dependencies[other]?.remove(item) }
                }
                // Interleaved external paths may require overlapping spans.
                guard remaining.isEmpty else { continue }
                let order = zip(ordered, ordered.dropFirst()).map { (last($0), first($1)) }
                let stacked = links + order
                if acyclic(total, stacked) { links = stacked }
            }
            layer = layers(total, links, kept: (0..<total).map { $0 >= n })
            // Each cluster's first and last layers close around what it holds.
            for cluster in (0..<clusterCount).reversed() {
                let firsts = directNodes[cluster].map { layer[$0] } + children[cluster + 1].map { layer[top($0)] }
                let lasts = directNodes[cluster].map { layer[$0] } + children[cluster + 1].map { layer[bottom($0)] }
                if let low = firsts.min() { layer[top(cluster)] = low - 1 }
                if let high = lasts.max() { layer[bottom(cluster)] = high + 1 }
            }
            let lowest = layer.min() ?? 0
            layer = layer.map { $0 - lowest }
        } else {
            layer = layers(n, ends)
        }
        try budget.check()

        // Each edge's text sits in the middle gap between its layers: in
        // that gap's one rank of placeholders, or staggered, each text in
        // a rank of its own there. With clusters, it sits outside every
        // frame the edge crosses, where it can.
        let layerCount = (layer.max() ?? 0) + 1
        var slots = [Int](repeating: 0, count: layerCount)
        var slot = [Int](repeating: 0, count: edges.count)
        var labelGap = [Int?](repeating: nil, count: edges.count)
        for (index, (from, to)) in layerEnds.enumerated() where edges[index].label != nil && layer[to] > layer[from] {
            var low = layer[from], high = layer[to]
            if grouped {
                let fromSet = Set(held[index].from), toSet = Set(held[index].to)
                for cluster in held[index].from where !toSet.contains(cluster) { low = max(low, layer[bottom(cluster)]) }
                for cluster in held[index].to where !fromSet.contains(cluster) { high = min(high, layer[top(cluster)]) }
                if high <= low { (low, high) = (layer[from], layer[to]) }
            }
            let gap = low + (high - low - 1) / 2
            labelGap[index] = gap
            if style.stagger {
                slot[index] = slots[gap]
                slots[gap] += 1
            }
        }
        var layerRank = [Int](repeating: 0, count: layerCount)
        for index in layerRank.indices.dropFirst() {
            layerRank[index] = layerRank[index - 1] + max(1, slots[index - 1]) + 1
        }
        /// The ranks each cluster spans.
        let spanTop = (0..<clusterCount).map { layerRank[layer[top($0)]] }
        let spanBottom = (0..<clusterCount).map { layerRank[layer[bottom($0)]] }

        // Vertices: the nodes, then each edge's placeholders. Nodes sit on
        // their layers' ranks; ranks between hold placeholders only. With
        // clusters, each vertex is held by one or none, and each cluster
        // has a border on either side in each rank it spans, its title, if
        // kept as a vertex, and a port where each edge ends on its frame.
        var rank = (0..<n).map { layerRank[layer[$0]] }
        var along = nodes.map(\.along)
        var across = nodes.map(\.across)
        var beside = nodes.map(\.beside)
        var nearRoom = nodes.map(\.near)
        var kind = [Kind](repeating: .node, count: n)
        var member: [Int?] = nodes.map(\.cluster)
        var chains: [[Int]] = []
        var labelVertex = [Int?](repeating: nil, count: edges.count)
        /// For each port, its cluster and whether it is on the frame's near
        /// side.
        var ports: [Int: (cluster: Int, near: Bool)] = [:]
        func add(_ r: Int, _ size: CGSize, _ type: Kind, _ cluster: Int?) -> Int {
            rank.append(r)
            along.append(size.height)
            across.append(size.width)
            beside.append(0)
            nearRoom.append(0)
            kind.append(type)
            member.append(cluster)
            return rank.count - 1
        }
        /// Whether outer is inner or holds it; no cluster holds them all.
        func holds(_ outer: Int?, _ inner: Int?) -> Bool {
            guard let outer else { return true }
            var at = inner
            while let cluster = at {
                if cluster == outer { return true }
                at = clusters[cluster].parent
            }
            return false
        }
        for (index, (from, to)) in ends.enumerated() {
            var first = from, last = to
            if from >= n {
                first = add(spanBottom[from - n], .zero, .placeholder, from - n)
                ports[first] = (from - n, false)
            }
            if to >= n {
                last = add(spanTop[to - n], .zero, .placeholder, to - n)
                ports[last] = (to - n, true)
            }
            var chain = [first]
            let low = rank[first] + 1, high = rank[last] - 1
            if rank.count + max(0, high - low + 1) > maxVertices {
                throw NotDrawn(reason: "the diagram is too large to draw")
            }
            let labelRank = labelGap[index].map { layerRank[$0] + 1 + slot[index] }
            if low <= high {
                for r in low...high {
                    let label = r == labelRank ? edges[index].label : nil
                    // In the innermost cluster spanning the rank that holds
                    // an end, the nearer end's if each end's is apart.
                    var cluster: Int?
                    if grouped {
                        let source = held[index].from.first { spanTop[$0] <= r && r <= spanBottom[$0] }
                        let target = held[index].to.first { spanTop[$0] <= r && r <= spanBottom[$0] }
                        if holds(source, target) {
                            cluster = target
                        } else if holds(target, source) {
                            cluster = source
                        } else {
                            cluster = r - rank[first] <= rank[last] - r ? source : target
                        }
                    }
                    let vertex = add(r, label.map { CGSize(width: $0.width, height: $0.height) } ?? .zero, .placeholder,
                                     cluster)
                    if label != nil { labelVertex[index] = vertex }
                    chain.append(vertex)
                }
            }
            chain.append(last)
            chains.append(chain)
        }
        var titles = [Int?](repeating: nil, count: clusterCount)
        var lefts = [[Int: Int]](repeating: [:], count: clusterCount)
        var rights = [[Int: Int]](repeating: [:], count: clusterCount)
        var borderOf = [Int: (cluster: Int, left: Bool)]()
        for (index, cluster) in clusters.enumerated() {
            if let title = cluster.title {
                // In the rank after its first, or before its last, so it
                // sits just past where edges into the cluster come in, the
                // frame's padding kept on its outer side.
                titles[index] = add(cluster.titleAtEnd ? spanBottom[index] - 1 : spanTop[index] + 1,
                                    CGSize(width: title.width, height: title.height + cluster.padding), .node, index)
            }
            for r in spanTop[index]...spanBottom[index] {
                let left = add(r, .zero, .border, index), right = add(r, .zero, .border, index)
                lefts[index][r] = left
                rights[index][r] = right
                beside[right] = cluster.beside
                borderOf[left] = (index, true)
                borderOf[right] = (index, false)
            }
        }
        let count = rank.count
        if count > maxVertices { throw NotDrawn(reason: "the diagram is too large to draw") }
        var up = [[Int]](repeating: [], count: count)
        var down = [[Int]](repeating: [], count: count)
        for chain in chains {
            for (a, b) in zip(chain, chain.dropFirst()) {
                down[a].append(b)
                up[b].append(a)
            }
        }
        // A cluster's borders run from rank to rank like an edge's, so an
        // edge passing it on the other side crosses them.
        for cluster in 0..<clusterCount where spanTop[cluster] < spanBottom[cluster] {
            for side in [lefts[cluster], rights[cluster]] {
                for r in spanTop[cluster]..<spanBottom[cluster] {
                    down[side[r]!].append(side[r + 1]!)
                    up[side[r + 1]!].append(side[r]!)
                }
            }
        }

        try budget.check()

        // Order within ranks. With clusters, each cluster's members are
        // kept together between its borders, its title first, and
        // clusters side by side keep one order in every rank.
        let top = rank.max() ?? 0
        var ranks = [[Int]](repeating: [], count: top + 1)
        var pos = [Int](repeating: 0, count: count)
        var byRank = [[Int]](repeating: [], count: top + 1)
        for vertex in 0..<count { byRank[rank[vertex]].append(vertex) }
        var siblings = children
        /// A rank's members in order of their keys, then of their ties,
        /// kept in their clusters.
        func arrange(_ r: Int, _ members: [Int], _ key: [Int: Double], _ tie: [Int: Double]) throws -> [Int] {
            var direct = [[Int]](repeating: [], count: clusterCount + 1)
            for vertex in members where kind[vertex] != .border && !titles.contains(vertex) {
                direct[member[vertex].map { $0 + 1 } ?? 0].append(vertex)
            }
            func build(_ level: Int) -> (order: [Int], sum: Double, count: Int) {
                var entries: [(order: [Int], key: Double, tie: Double, cluster: Int?)] = []
                var sum = 0.0, total = 0
                for vertex in direct[level] {
                    entries.append(([vertex], key[vertex]!, tie[vertex]!, nil))
                    sum += key[vertex]!
                    total += 1
                }
                for cluster in children[level] {
                    guard let left = lefts[cluster][r], let right = rights[cluster][r] else { continue }
                    let inner = build(cluster + 1)
                    let mean = inner.count > 0 ? inner.sum / Double(inner.count) : key[left]!
                    var order = [left]
                    if let title = titles[cluster], rank[title] == r { order.append(title) }
                    entries.append((order + inner.order + [right], mean, tie[left]!, cluster))
                    sum += inner.count > 0 ? inner.sum : mean
                    total += max(1, inner.count)
                }
                let sorted = entries.sorted { ($0.key, $0.tie) < ($1.key, $1.tie) }
                // Clusters fill the places clusters took, in their order.
                var result = sorted
                let places = sorted.indices.filter { sorted[$0].cluster != nil }
                let ordered = siblings[level].compactMap { cluster in sorted.first { $0.cluster == cluster } }
                for (place, entry) in zip(places, ordered) { result[place] = entry }
                return (result.flatMap(\.order), sum, total)
            }
            let order = build(0).order
            guard order.count == members.count else { throw NotDrawn(reason: "the diagram's groups don't nest") }
            return order
        }
        /// Each cluster's place among those beside it: its mean place in
        /// the ranks it spans.
        func orderSiblings() {
            var place = [Double](repeating: 0, count: clusterCount)
            for cluster in 0..<clusterCount {
                let found = lefts[cluster].map { r, vertex in Double(pos[vertex]) / Double(max(1, ranks[r].count)) }
                place[cluster] = found.reduce(0, +) / Double(max(1, found.count))
            }
            for level in siblings.indices {
                let previous = siblings[level]
                siblings[level] = previous.enumerated().sorted { a, b in
                    (place[a.element], a.offset) < (place[b.element], b.offset)
                }.map(\.element)
            }
        }
        // The first order, rank by rank down, by the mean place of each
        // vertex's neighbors above, ties kept in the order vertices were
        // made, then sweeps that keep the order with fewest crossings.
        // With clusters, the first order is found twice, the second time
        // with clusters beside each other in their order from the first.
        // The whole is tried again from other orders of ties, keeping
        // whichever crosses least: sweeps settle where the first order
        // leads them, and can leave a crossing another start avoids.
        var best = ranks
        var fewest = Int.max
        for start in 0..<(grouped || count <= restartLimit ? orderStarts : 1) where fewest > 0 {
            siblings = children
            let tieOrder = { (vertex: Int) -> Double in
                guard start > 0 else { return Double(vertex) }
                let mixed: UInt64 = (UInt64(vertex) &+ UInt64(start) &* 0x632B_E59B_D9B4_E019) &* 0x9E37_79B9_7F4A_7C15
                return Double(mixed >> 11)
            }
            for round in 0..<(grouped ? 2 : 1) {
                if round > 0 { orderSiblings() }
                for r in 0...top {
                    let members = byRank[r]
                    let keys = members.map { vertex -> Double in
                        let above = up[vertex]
                        return above.isEmpty ? tieOrder(vertex)
                            : above.map { Double(pos[$0]) }.reduce(0, +) / Double(above.count)
                    }
                    let order: [Int]
                    if grouped {
                        order = try arrange(r, members, Dictionary(uniqueKeysWithValues: zip(members, keys)),
                                            Dictionary(uniqueKeysWithValues: members.map { ($0, tieOrder($0)) }))
                    } else {
                        order = members.indices.sorted {
                            (keys[$0], tieOrder(members[$0])) < (keys[$1], tieOrder(members[$1]))
                        }.map { members[$0] }
                    }
                    ranks[r] = order
                    for (index, vertex) in order.enumerated() { pos[vertex] = index }
                }
            }
            var found = crossings(ranks, pos, down)
            if found < fewest {
                fewest = found
                best = ranks
            }
            for sweep in 0..<orderSweeps where fewest > 0 {
                try budget.check()
                let downward = sweep % 2 == 0
                let order = downward ? Array(stride(from: 1, through: top, by: 1))
                    : Array(stride(from: top - 1, through: 0, by: -1))
                for r in order {
                    let members = ranks[r]
                    let keys = members.map { vertex -> Double in
                        let near = downward ? up[vertex] : down[vertex]
                        return near.isEmpty ? Double(pos[vertex])
                            : near.map { Double(pos[$0]) }.reduce(0, +) / Double(near.count)
                    }
                    let sorted: [Int]
                    if grouped {
                        sorted = try arrange(r, members, Dictionary(uniqueKeysWithValues: zip(members, keys)),
                                             Dictionary(uniqueKeysWithValues: members.map { ($0, Double(pos[$0])) }))
                    } else {
                        sorted = members.indices.sorted { (keys[$0], pos[members[$0]]) < (keys[$1], pos[members[$1]]) }
                            .map { members[$0] }
                    }
                    ranks[r] = sorted
                    for (index, vertex) in sorted.enumerated() { pos[vertex] = index }
                }
                found = crossings(ranks, pos, down)
                if found < fewest {
                    fewest = found
                    best = ranks
                }
            }
        }
        ranks = best
        for members in ranks {
            for (index, vertex) in members.enumerated() { pos[vertex] = index }
        }

        // Positions across.
        func gap(_ a: Int, _ b: Int) -> CGFloat {
            let ka: Kind = kind[a] == .border ? .node : kind[a], kb: Kind = kind[b] == .border ? .node : kind[b]
            return switch (ka, kb) {
            case (.node, .node): style.nodeGap
            case (.placeholder, .placeholder): style.placeholderGap
            default: style.mixedGap
            }
        }
        func separation(_ a: Int, _ b: Int) -> CGFloat {
            var space = gap(a, b)
            // Inside a frame, its padding keeps what it holds from it.
            if let border = borderOf[a], border.left {
                let cluster = clusters[border.cluster]
                let closing = borderOf[b].map { $0.cluster == border.cluster && !$0.left } ?? false
                space = cluster.padding + cluster.band + (closing ? cluster.padding : 0)
            } else if let border = borderOf[b], !border.left {
                space = clusters[border.cluster].padding
            }
            return across[a] / 2 + beside[a] + space + nearRoom[b] + across[b] / 2
        }
        func weight(_ a: Int, _ b: Int) -> CGFloat {
            switch (kind[a], kind[b]) {
            case (.placeholder, .placeholder): style.straightness
            case (.border, .border): borderWeight
            case (.node, .node): 1
            default: 2
            }
        }
        /// Each title's cluster, which keeps it against its near border.
        var titleOf: [Int: Int] = [:]
        for (cluster, title) in titles.enumerated() { if let title { titleOf[title] = cluster } }
        var x = [CGFloat](repeating: 0, count: count)
        for members in ranks {
            var at: CGFloat = 0
            for (index, vertex) in members.enumerated() {
                if index > 0 { at += separation(members[index - 1], vertex) }
                x[vertex] = at
            }
        }
        for pass in 0..<placementPasses {
            try budget.check()
            let both = pass >= placementPasses - 2
            let downward = pass % 2 == 0
            let order = downward ? Array(0...top) : Array((0...top).reversed())
            for r in order {
                let members = ranks[r]
                guard !members.isEmpty else { continue }
                var desired: [CGFloat] = []
                var weights: [CGFloat] = []
                for vertex in members {
                    let near = both ? up[vertex] + down[vertex] : (downward ? up[vertex] : down[vertex])
                    var total: CGFloat = 0, sum: CGFloat = 0
                    for other in near {
                        let w = weight(vertex, other)
                        total += w
                        sum += w * x[other]
                    }
                    if let cluster = titleOf[vertex], let left = lefts[cluster][r] {
                        total += 1
                        sum += x[left] + separation(left, vertex)
                    }
                    if total > 0 {
                        desired.append(sum / total)
                        weights.append(total)
                    } else {
                        desired.append(x[vertex])
                        weights.append(0.1)
                    }
                }
                let gaps = zip(members, members.dropFirst()).map { separation($0, $1) }
                let settled = settle(desired, weights, gaps)
                for (index, vertex) in members.enumerated() { x[vertex] = settled[index] }
            }
        }
        if grouped {
            // Each cluster's borders line up, just clear of what it holds in
            // every rank, and everything beside them makes room.
            var blockOf = Array(0..<count)
            for cluster in 0..<clusterCount {
                for vertex in lefts[cluster].values { blockOf[vertex] = count + 2 * cluster }
                for vertex in rights[cluster].values { blockOf[vertex] = count + 2 * cluster + 1 }
            }
            let blocks = count + 2 * clusterCount
            // A border's place is found from what it holds: the left as far
            // left as the first thing it holds in any rank allows, the right
            // as far right as the last. Its own place, which only follows
            // the borders above and below, may have drifted.
            var want = [CGFloat](repeating: -.infinity, count: blocks)
            for vertex in 0..<count where borderOf[vertex] == nil { want[vertex] = x[vertex] }
            /// Where a vertex is wanted: a border of a cluster inside, found
            /// first, where its cluster's are.
            func wanted(_ vertex: Int) -> CGFloat { want[blockOf[vertex]] }
            for cluster in (0..<clusterCount).reversed() {
                var low = CGFloat.infinity, high = -CGFloat.infinity
                for (r, left) in lefts[cluster] {
                    let right = rights[cluster][r]!
                    let first = pos[left] + 1, last = pos[right] - 1
                    guard first <= last else { continue }
                    low = min(low, wanted(ranks[r][first]) - separation(left, ranks[r][first]))
                    high = max(high, wanted(ranks[r][last]) + separation(ranks[r][last], right))
                }
                if low == .infinity {
                    low = lefts[cluster].values.map { x[$0] }.min() ?? 0
                    high = rights[cluster].values.map { x[$0] }.max() ?? 0
                }
                want[count + 2 * cluster] = low
                want[count + 2 * cluster + 1] = high
            }
            var after = [[(block: Int, space: CGFloat)]](repeating: [], count: blocks)
            var waiting = [Int](repeating: 0, count: blocks)
            for members in ranks {
                for (a, b) in zip(members, members.dropFirst()) {
                    after[blockOf[a]].append((blockOf[b], separation(a, b)))
                    waiting[blockOf[b]] += 1
                }
            }
            // A cluster pushed aside carries what it holds with it, so what
            // lines up inside it stays lined up: the blocks inside it, its
            // right border's included, move as far as its left border is
            // pushed past where it is wanted. Nothing inside a cluster is
            // placed before its left border, since each rank's first thing
            // inside it follows it.
            var inside = [[Int]](repeating: [], count: clusterCount)
            for vertex in 0..<count where borderOf[vertex] == nil {
                var at = member[vertex]
                while let cluster = at {
                    inside[cluster].append(vertex)
                    at = clusters[cluster].parent
                }
            }
            for cluster in 0..<clusterCount {
                inside[cluster].append(count + 2 * cluster + 1)
                var at = clusters[cluster].parent
                while let outer = at {
                    inside[outer] += [count + 2 * cluster, count + 2 * cluster + 1]
                    at = clusters[outer].parent
                }
            }
            var placed = want
            var base = want
            var queue = (0..<blocks).filter { waiting[$0] == 0 }
            var head = 0
            while head < queue.count {
                let block = queue[head]
                head += 1
                if block >= count && (block - count) % 2 == 0 {
                    let cluster = (block - count) / 2
                    let pushed = placed[block] - base[block]
                    if pushed > 0 {
                        for moved in inside[cluster] {
                            placed[moved] += pushed
                            base[moved] += pushed
                        }
                    }
                }
                for next in after[block] {
                    placed[next.block] = max(placed[next.block], placed[block] + next.space)
                    waiting[next.block] -= 1
                    if waiting[next.block] == 0 { queue.append(next.block) }
                }
            }
            guard queue.count == blocks else { throw NotDrawn(reason: "the diagram's groups overlap") }
            for vertex in 0..<count { x[vertex] = placed[blockOf[vertex]] }
        }
        // Ports: a node's edges leave its far side and enter its near side
        // apart, in the order of their other ends. Edges between the same
        // two vertices share their other end, so ports are kept per edge.
        var leaving = [[Int]](repeating: [], count: n)
        var entering = [[Int]](repeating: [], count: n)
        for (index, chain) in chains.enumerated() {
            if chain[0] < n { leaving[chain[0]].append(index) }
            if chain[chain.count - 1] < n { entering[chain[chain.count - 1]].append(index) }
        }
        /// Each edge's offset across its node where it leaves and where it
        /// enters.
        func spreadPorts() -> (out: [CGFloat], in: [CGFloat]) {
            var outPort = [CGFloat](repeating: 0, count: edges.count)
            var inPort = [CGFloat](repeating: 0, count: edges.count)
            for node in 0..<n {
                for (list, isOut) in [(leaving[node], true), (entering[node], false)] where !list.isEmpty {
                    let sorted = list.sorted { a, b in
                        let ca = chains[a], cb = chains[b]
                        let na = isOut ? ca[1] : ca[ca.count - 2], nb = isOut ? cb[1] : cb[cb.count - 2]
                        return (x[na], a) < (x[nb], b)
                    }
                    let usable = nodes[node].outline.portSpan(along: along[node], across: across[node])
                    let step = sorted.count > 1 ? min(portStep, usable / CGFloat(sorted.count - 1)) : 0
                    for (index, edge) in sorted.enumerated() {
                        let offset = (CGFloat(index) - CGFloat(sorted.count - 1) / 2) * step
                        if isOut { outPort[edge] = offset } else { inPort[edge] = offset }
                    }
                }
            }
            return (outPort, inPort)
        }

        // Each edge's text and bends line up, so the edge runs straight
        // between them and turns only near its ends: with one of its ends
        // where every rank they're in has room for them there, so it turns
        // once, near the other; else as near one as they all have room.
        // That is the end with fewer edges beside it on its node, else the
        // other. Nothing changes order or widens the drawing, so crossings,
        // frames and the space between neighbors are kept. Edges lined up
        // make room for others, so it's done until none move.
        do {
            let (outPort, inPort) = spreadPorts()
            // Typed: Xcode 26's compiler can't check these in reasonable
            // time untyped.
            let nearSides: [CGFloat] = (0..<count).map { vertex -> CGFloat in
                x[vertex] - across[vertex] / 2 - nearRoom[vertex]
            }
            let farSides: [CGFloat] = (0..<count).map { vertex -> CGFloat in
                x[vertex] + across[vertex] / 2 + beside[vertex]
            }
            let lowest: CGFloat = nearSides.min() ?? 0, highest: CGFloat = farSides.max() ?? 0
            /// Where an edge meets an end: a node's port, or a frame's.
            func meets(_ vertex: Int, _ offset: CGFloat) -> CGFloat {
                vertex < n ? x[vertex] + offset : x[vertex]
            }
            /// Where vertex has room, between its neighbors and in the drawing.
            func room(_ vertex: Int) -> ClosedRange<CGFloat>? {
                let half: CGFloat = across[vertex] / 2
                var low: CGFloat = lowest + half + nearRoom[vertex]
                var high: CGFloat = highest - half - beside[vertex]
                let members = ranks[rank[vertex]], at = pos[vertex]
                if at > 0 { low = max(low, x[members[at - 1]] + separation(members[at - 1], vertex)) }
                if at + 1 < members.count { high = min(high, x[members[at + 1]] - separation(vertex, members[at + 1])) }
                return low <= high ? low...high : nil
            }
            for _ in 0..<4 {
                var moved = false
                for (index, chain) in chains.enumerated() where chain.count > 2 {
                    let first = chain[0], last = chain[chain.count - 1]
                    let start = meets(first, outPort[index]), end = meets(last, inPort[index])
                    let besideStart = first < n ? leaving[first].count : 1
                    let besideEnd = last < n ? entering[last].count : 1
                    let targets = besideEnd < besideStart ? [end, start] : [start, end]
                    /// Lines up a run of the edge's bends, returning whether
                    /// they all had room to.
                    func line(_ run: ArraySlice<Int>) -> Bool {
                        let rooms = run.compactMap(room)
                        guard rooms.count == run.count else { return false }
                        let low: CGFloat = rooms.map(\.lowerBound).max()!
                        let high: CGFloat = rooms.map(\.upperBound).min()!
                        guard low <= high + 0.01 else { return false }
                        let fitting: CGFloat? = targets.first { target -> Bool in
                            target >= low - 0.01 && target <= high + 0.01
                        }
                        let nearest: CGFloat = min(max(targets[0], low), max(low, high))
                        let target: CGFloat = fitting ?? nearest
                        for vertex in run where abs(x[vertex] - target) > 0.01 {
                            x[vertex] = target
                            moved = true
                        }
                        return true
                    }
                    let inner = chain[1..<(chain.count - 1)]
                    if line(inner) { continue }
                    // Bends in different frames may have no room in common;
                    // those in each line up apart, turning where it crosses
                    // a frame's border.
                    var from = inner.startIndex
                    for at in inner.indices where at + 1 == inner.endIndex || member[inner[at + 1]] != member[inner[from]] {
                        _ = line(inner[from...at])
                        from = at + 1
                    }
                }
                if !moved { break }
            }
        }

        let left = (0..<count).map { x[$0] - across[$0] / 2 - nearRoom[$0] }.min() ?? 0
        for vertex in 0..<count { x[vertex] -= left }
        // Typed: Xcode 26's compiler can't check it in reasonable time untyped.
        let rightEdges: [CGFloat] = (0..<count).map { vertex -> CGFloat in
            x[vertex] + across[vertex] / 2 + beside[vertex]
        }
        let width = rightEdges.max() ?? 0

        // Positions along.
        var thickness = [CGFloat](repeating: 0, count: top + 1)
        for vertex in 0..<count { thickness[rank[vertex]] = max(thickness[rank[vertex]], along[vertex]) }
        for node in 0..<n { thickness[rank[node]] = max(thickness[rank[node]], nodes[node].besideAlong) }
        var rankTop = [CGFloat](repeating: 0, count: top + 1)
        var y = [CGFloat](repeating: 0, count: count)
        func stack() {
            for r in 0..<top {
                var travel: CGFloat = 0
                for a in ranks[r] {
                    for b in down[a] { travel = max(travel, abs(x[a] - x[b])) }
                }
                rankTop[r + 1] = rankTop[r] + thickness[r] + style.extraLayerGap + min(maxLayerGap, max(layerGap, travel * 0.3))
            }
            y = (0..<count).map { rankTop[rank[$0]] + thickness[rank[$0]] / 2 }
        }
        stack()

        // Each cluster's frame along the flow: around the nodes and texts it
        // holds and the frames of the clusters it holds, padded, and its
        // title, which carries its padding; at least its length; and within
        // the ranks it spans, so an edge passing beside it bends clear of
        // its corners. A frame that won't fit its length in the ranks it
        // spans has its last rank made thicker.
        var spans = [(low: CGFloat, high: CGFloat)](repeating: (0, 0), count: clusterCount)
        func frame() -> Bool {
            var short = false
            for cluster in (0..<clusterCount).reversed() {
                let padding = clusters[cluster].padding
                var low = CGFloat.infinity, high = -CGFloat.infinity
                for vertex in 0..<count where member[vertex] == cluster
                    && (kind[vertex] == .node || kind[vertex] == .placeholder && along[vertex] > 0) {
                    let half = max(along[vertex], vertex < n ? nodes[vertex].besideAlong : 0) / 2
                    let pad = titleOf[vertex] == nil ? padding : 0
                    low = min(low, y[vertex] - half - pad)
                    high = max(high, y[vertex] + half + pad)
                }
                for child in children[cluster + 1] {
                    low = min(low, spans[child].low - padding)
                    high = max(high, spans[child].high + padding)
                }
                let first = rankTop[spanTop[cluster]]
                let room = rankTop[spanBottom[cluster]] + thickness[spanBottom[cluster]]
                if low > high {
                    low = first
                    high = room
                }
                low = max(low, first)
                high = max(min(high, room), low + clusters[cluster].length)
                if high > room + 0.01 {
                    thickness[spanBottom[cluster]] += high - room
                    short = true
                }
                spans[cluster] = (low, high)
            }
            return short
        }
        var rounds = 0
        while frame(), rounds <= clusterCount {
            stack()
            rounds += 1
        }
        let height = rankTop[top] + thickness[top]
        var frames: [CGRect] = []
        for cluster in 0..<clusterCount {
            let low = x[lefts[cluster][spanTop[cluster]]!], high = x[rights[cluster][spanTop[cluster]]!]
            frames.append(CGRect(x: low, y: spans[cluster].low, width: high - low,
                                 height: spans[cluster].high - spans[cluster].low))
        }

        // Ports: a node's edges leave its far side and enter its near side
        // apart, in the order of their other ends. An edge ending on a
        // cluster's frame ends where it meets the frame.
        func port(_ vertex: Int, _ offset: CGFloat, far: Bool) -> CGPoint {
            if let found = ports[vertex] {
                let frame = frames[found.cluster]
                return CGPoint(x: x[vertex], y: found.near ? frame.minY : frame.maxY)
            }
            let reach = nodes[vertex].outline.reachAlong(offset, half: CGSize(width: along[vertex] / 2,
                                                                             height: across[vertex] / 2))
            return CGPoint(x: x[vertex] + offset, y: y[vertex] + (far ? reach : -reach))
        }
        let (outPort, inPort) = spreadPorts()

        /// Where an edge may pass a placeholder in its rank.
        func passing(_ vertex: Int) -> ClosedRange<CGFloat> {
            var low: CGFloat = 0, high: CGFloat = width
            let members = ranks[rank[vertex]], at = pos[vertex]
            /// Whether other is a placeholder without text, whose edge may
            /// pass it by.
            func bare(_ other: Int) -> Bool { kind[other] == .placeholder && along[other] == 0 }
            if at > 0 {
                let other = members[at - 1]
                let halfway: CGFloat = (x[other] + x[vertex]) / 2
                low = bare(other) ? halfway : x[other] + separation(other, vertex)
            }
            if at + 1 < members.count {
                let other = members[at + 1]
                let halfway: CGFloat = (x[other] + x[vertex]) / 2
                high = bare(other) ? halfway : x[other] - separation(vertex, other)
            }
            return min(low, x[vertex])...max(high, x[vertex])
        }
        var routes: [[CGPoint]] = []
        var labels: [CGPoint?] = []
        for (index, chain) in chains.enumerated() {
            let start = port(chain[0], outPort[index], far: true)
            let end = port(chain[chain.count - 1], inPort[index], far: false)
            let inner = Array(chain.dropFirst().dropLast())
            // A long edge runs through its placeholders only where it must
            // turn: one that the curve between its neighbors' waypoints
            // passes within its room of, all the way through its rank, is
            // passed by, so the edge doesn't wobble at every layer. Its
            // room reaches as near what's beside it as it could be placed,
            // and half way to a placeholder beside it, whose edge may pass
            // it by too. Its text's placeholder is always kept.
            var kept = Set<Int>()
            func keep(_ from: Int, _ to: Int, _ a: CGPoint, _ b: CGPoint) {
                guard from < to else { return }
                var farthest = -1
                var most: CGFloat = 0
                for at in from..<to {
                    let vertex = inner[at]
                    var off = CGFloat.infinity
                    if vertex != labelVertex[index] {
                        let r = rank[vertex], room = passing(vertex)
                        off = 0
                        for along in [rankTop[r], rankTop[r] + thickness[r] / 2, rankTop[r] + thickness[r]] {
                            let curve: CGFloat = Self.curveX(from: a, to: b, at: along)
                            let before: CGFloat = room.lowerBound - curve, past: CGFloat = curve - room.upperBound
                            off = max(off, before, past)
                        }
                    }
                    if off > most {
                        most = off
                        farthest = at
                    }
                }
                guard farthest >= 0, most > 0.5 else { return }
                let vertex = inner[farthest], r = rank[vertex]
                kept.insert(vertex)
                keep(from, farthest, a, CGPoint(x: x[vertex], y: rankTop[r]))
                keep(farthest + 1, to, CGPoint(x: x[vertex], y: rankTop[r] + thickness[r]), b)
            }
            keep(0, inner.count, start, end)
            var points = [start]
            for vertex in inner where kept.contains(vertex) {
                let r = rank[vertex]
                points.append(CGPoint(x: x[vertex], y: rankTop[r]))
                if thickness[r] > 0 { points.append(CGPoint(x: x[vertex], y: rankTop[r] + thickness[r])) }
            }
            points.append(end)
            routes.append(reversed[index] ? points.reversed() : points)
            labels.append(labelVertex[index].map { CGPoint(x: x[$0], y: y[$0]) })
        }
        var placed = Placed(centers: (0..<n).map { CGPoint(x: x[$0], y: y[$0]) }, routes: routes, labels: labels,
                            size: CGSize(width: width, height: height), crossings: fewest, openEnds: openEnds, frames: frames)
        if grouped {
            // A cluster's first and last ranks may hold nothing drawn, its
            // title being past them; the drawing ends where what is drawn
            // does.
            var low = CGFloat.infinity, high = -CGFloat.infinity
            for node in 0..<n {
                let half = max(along[node], nodes[node].besideAlong) / 2
                low = min(low, y[node] - half)
                high = max(high, y[node] + half)
            }
            for frame in frames {
                low = min(low, frame.minY)
                high = max(high, frame.maxY)
            }
            for (index, label) in labelVertex.enumerated() {
                guard let vertex = label, let size = edges[index].label else { continue }
                low = min(low, y[vertex] - size.height / 2)
                high = max(high, y[vertex] + size.height / 2)
            }
            for point in routes.joined() {
                low = min(low, point.y)
                high = max(high, point.y)
            }
            if low.isFinite && (low != 0 || high != height) {
                placed.centers = placed.centers.map { CGPoint(x: $0.x, y: $0.y - low) }
                placed.routes = placed.routes.map { $0.map { CGPoint(x: $0.x, y: $0.y - low) } }
                placed.labels = placed.labels.map { $0.map { CGPoint(x: $0.x, y: $0.y - low) } }
                placed.frames = placed.frames.map { $0.offsetBy(dx: 0, dy: -low) }
                placed.size.height = high - low
            }
        }
        return placed
    }

    /// How far along the flow the controls of the curve an edge is drawn
    /// with between two points reach, as a share of the way between them
    /// along it. Half gives an even S. One running more than eight times as
    /// far across as along turns sooner and crosses in a straighter line,
    /// down to a quarter at sixteen times.
    static func ease(across: CGFloat, along: CGFloat) -> CGFloat {
        let across: CGFloat = abs(across), along: CGFloat = abs(along)
        guard across > 0 else { return 0.5 }
        let share: CGFloat = 4 * along / across
        return max(0.25, min(0.5, share))
    }

    /// Where across the flow the curve from a to b that leaves and arrives
    /// along the flow, as edges are drawn, is when it's along at y.
    static func curveX(from a: CGPoint, to b: CGPoint, at y: CGFloat) -> CGFloat {
        let h = b.y - a.y
        guard h > 0 else { return a.x }
        // Its controls are k of the way along, after a and before b, so
        // along it runs a + h(3k t(1-t)² + 3(1-k) t²(1-t) + t³), which only
        // increases.
        let k = ease(across: b.x - a.x, along: h)
        let target = min(1, max(0, (y - a.y) / h))
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<24 {
            let t: CGFloat = (low + high) / 2, s: CGFloat = 1 - t
            let leaving: CGFloat = 3 * k * t * s * s
            let arriving: CGFloat = 3 * (1 - k) * t * t * s
            let along: CGFloat = leaving + arriving + t * t * t
            if along < target { low = t } else { high = t }
        }
        let t = (low + high) / 2
        return a.x + (b.x - a.x) * (3 * t * t - 2 * t * t * t)
    }

    /// The edges a depth-first walk from each node in order finds returning
    /// to a node it is still walking: turned around, they leave no loops.
    static func backEdges(_ count: Int, _ edges: [Edge]) -> [Bool] {
        var outgoing = [[Int]](repeating: [], count: count)
        for (index, edge) in edges.enumerated() { outgoing[edge.from].append(index) }
        var state = [Int](repeating: 0, count: count)
        var back = [Bool](repeating: false, count: edges.count)
        for root in 0..<count where state[root] == 0 {
            var stack: [(node: Int, next: Int)] = [(root, 0)]
            state[root] = 1
            while let last = stack.last {
                if last.next < outgoing[last.node].count {
                    let edge = outgoing[last.node][last.next]
                    stack[stack.count - 1].next += 1
                    let target = edges[edge].to
                    if state[target] == 1 {
                        back[edge] = true
                    } else if state[target] == 0 {
                        state[target] = 1
                        stack.append((target, 0))
                    }
                } else {
                    state[last.node] = 2
                    stack.removeLast()
                }
            }
        }
        return back
    }

    /// Whether following ends from node to node never comes back.
    static func acyclic(_ count: Int, _ ends: [(Int, Int)]) -> Bool {
        var successors = [[Int]](repeating: [], count: count)
        var waiting = [Int](repeating: 0, count: count)
        for (from, to) in ends {
            successors[from].append(to)
            waiting[to] += 1
        }
        var queue = (0..<count).filter { waiting[$0] == 0 }
        var head = 0
        while head < queue.count {
            for next in successors[queue[head]] {
                waiting[next] -= 1
                if waiting[next] == 0 { queue.append(next) }
            }
            head += 1
        }
        return queue.count == count
    }

    /// Each node's layer: one past its deepest predecessor, with a source
    /// that isn't kept where it is moved down to sit just above its nearest
    /// successor.
    static func layers(_ count: Int, _ ends: [(Int, Int)], kept: [Bool]? = nil) -> [Int] {
        var successors = [[Int]](repeating: [], count: count)
        var predecessors = [[Int]](repeating: [], count: count)
        var waiting = [Int](repeating: 0, count: count)
        for (from, to) in ends {
            successors[from].append(to)
            predecessors[to].append(from)
            waiting[to] += 1
        }
        var layer = [Int](repeating: 0, count: count)
        var queue = (0..<count).filter { waiting[$0] == 0 }
        var head = 0
        while head < queue.count {
            let node = queue[head]
            head += 1
            for next in successors[node] {
                layer[next] = max(layer[next], layer[node] + 1)
                waiting[next] -= 1
                if waiting[next] == 0 { queue.append(next) }
            }
        }
        for node in 0..<count where predecessors[node].isEmpty && !successors[node].isEmpty && kept?[node] != true {
            layer[node] = (successors[node].map { layer[$0] }.min() ?? 1) - 1
        }
        return layer
    }

    /// How many pairs of edges cross between neighboring ranks: for each
    /// rank, the inversions among its edges' lower ends once sorted by their
    /// upper ends, counted with a Fenwick tree.
    static func crossings(_ ranks: [[Int]], _ pos: [Int], _ down: [[Int]]) -> Int {
        ranks.reduce(0) { $0 + crossings(below: $1, pos, down) }
    }

    /// How many pairs of edges from members, one rank, to the next cross.
    static func crossings(below members: [Int], _ pos: [Int], _ down: [[Int]]) -> Int {
        var hops: [(upper: Int, lower: Int)] = []
        var width = 0
        for vertex in members {
            for next in down[vertex] {
                hops.append((upper: pos[vertex], lower: pos[next]))
                width = max(width, pos[next] + 1)
            }
        }
        guard hops.count > 1 else { return 0 }
        hops.sort { ($0.upper, $0.lower) < ($1.upper, $1.lower) }
        var tree = [Int](repeating: 0, count: width + 1)
        var total = 0, seen = 0
        for hop in hops {
            // Hops seen so far whose lower end is at or left of this one's.
            var index = hop.lower + 1, atOrLeft = 0
            while index > 0 {
                atOrLeft += tree[index]
                index -= index & -index
            }
            total += seen - atOrLeft
            index = hop.lower + 1
            while index <= width {
                tree[index] += 1
                index += index & -index
            }
            seen += 1
        }
        return total
    }

    /// Positions in order as near desired as their weights ask, each at
    /// least its gap past the one before: the weighted least-squares fit,
    /// found by pooling neighbors that would collide.
    static func settle(_ desired: [CGFloat], _ weights: [CGFloat], _ gaps: [CGFloat]) -> [CGFloat] {
        let count = desired.count
        guard count > 0 else { return [] }
        var offsets = [CGFloat](repeating: 0, count: count)
        for index in 1..<count { offsets[index] = offsets[index - 1] + gaps[index - 1] }
        var blocks: [(weight: CGFloat, total: CGFloat, size: Int)] = []
        for index in 0..<count {
            var block = (weight: weights[index], total: weights[index] * (desired[index] - offsets[index]), size: 1)
            while let last = blocks.last, last.total / last.weight >= block.total / block.weight {
                block = (weight: last.weight + block.weight, total: last.total + block.total, size: last.size + block.size)
                blocks.removeLast()
            }
            blocks.append(block)
        }
        var result: [CGFloat] = []
        result.reserveCapacity(count)
        for block in blocks {
            let value = block.total / block.weight
            for _ in 0..<block.size { result.append(value + offsets[result.count]) }
        }
        return result
    }
}
