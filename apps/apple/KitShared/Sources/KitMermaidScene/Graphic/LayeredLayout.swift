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
enum LayeredLayout {
    struct Node {
        /// The node's extent along the flow and across it.
        var along: CGFloat
        var across: CGFloat
        /// Room kept past its far side across the flow, such as for a loop
        /// on itself.
        var beside: CGFloat = 0
        /// The extent along the flow of what is kept beside it, centered on
        /// it, when that is more than its own: its rank is made that thick.
        var besideAlong: CGFloat = 0
        /// The outline its edges meet.
        var outline = Outline.box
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
    static let placementPasses = 16

    private enum Kind { case node, placeholder }

    static func place(_ nodes: [Node], _ edges: [Edge], style: Style = .standard,
                      budget: LayoutBudget) throws -> Placed {
        let n = nodes.count
        guard n > 0 else { return Placed(centers: [], routes: [], labels: [], size: .zero, crossings: 0) }
        let reversed = backEdges(n, edges)
        // Each edge with its ends in the order layout runs it.
        let ends = edges.indices.map { reversed[$0] ? (edges[$0].to, edges[$0].from) : (edges[$0].from, edges[$0].to) }
        let layer = layers(n, ends)
        try budget.check()

        // Each edge's text sits in the middle gap between its layers: in
        // that gap's one rank of placeholders, or staggered, each text in
        // a rank of its own there.
        let layerCount = (layer.max() ?? 0) + 1
        var slots = [Int](repeating: 0, count: layerCount)
        var slot = [Int](repeating: 0, count: edges.count)
        var labelGap = [Int?](repeating: nil, count: edges.count)
        for (index, (from, to)) in ends.enumerated() where edges[index].label != nil && layer[to] > layer[from] {
            let gap = layer[from] + (layer[to] - layer[from] - 1) / 2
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

        // Vertices: the nodes, then each edge's placeholders. Nodes sit on
        // their layers' ranks; ranks between hold placeholders only.
        var rank = layer.map { layerRank[$0] }
        var along = nodes.map(\.along)
        var across = nodes.map(\.across)
        var beside = nodes.map(\.beside)
        var kind = [Kind](repeating: .node, count: n)
        var chains: [[Int]] = []
        var labelVertex = [Int?](repeating: nil, count: edges.count)
        for (index, (from, to)) in ends.enumerated() {
            var chain = [from]
            let first = rank[from] + 1, last = rank[to] - 1
            if rank.count + max(0, last - first + 1) > maxVertices {
                throw NotDrawn(reason: "the diagram is too large to draw")
            }
            let labelRank = labelGap[index].map { layerRank[$0] + 1 + slot[index] }
            if first <= last {
                for r in first...last {
                    let label = r == labelRank ? edges[index].label : nil
                    rank.append(r)
                    along.append(label?.height ?? 0)
                    across.append(label?.width ?? 0)
                    beside.append(0)
                    kind.append(.placeholder)
                    if label != nil { labelVertex[index] = rank.count - 1 }
                    chain.append(rank.count - 1)
                }
            }
            chain.append(to)
            chains.append(chain)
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

        try budget.check()

        // Order within ranks.
        let top = rank.max() ?? 0
        var ranks = [[Int]](repeating: [], count: top + 1)
        var pos = [Int](repeating: 0, count: count)
        var byRank = [[Int]](repeating: [], count: top + 1)
        for vertex in 0..<count { byRank[rank[vertex]].append(vertex) }
        for r in 0...top {
            let members = byRank[r]
            let keys = members.map { vertex -> Double in
                let above = up[vertex]
                return above.isEmpty ? Double(vertex) : above.map { Double(pos[$0]) }.reduce(0, +) / Double(above.count)
            }
            let order = members.indices.sorted { (keys[$0], members[$0]) < (keys[$1], members[$1]) }.map { members[$0] }
            ranks[r] = order
            for (index, vertex) in order.enumerated() { pos[vertex] = index }
        }
        var best = ranks
        var fewest = crossings(ranks, pos, down)
        for sweep in 0..<orderSweeps where fewest > 0 {
            try budget.check()
            let downward = sweep % 2 == 0
            let order = downward ? Array(stride(from: 1, through: top, by: 1)) : Array(stride(from: top - 1, through: 0, by: -1))
            for r in order {
                let members = ranks[r]
                let keys = members.map { vertex -> Double in
                    let near = downward ? up[vertex] : down[vertex]
                    return near.isEmpty ? Double(pos[vertex]) : near.map { Double(pos[$0]) }.reduce(0, +) / Double(near.count)
                }
                let sorted = members.indices.sorted { (keys[$0], pos[members[$0]]) < (keys[$1], pos[members[$1]]) }
                    .map { members[$0] }
                ranks[r] = sorted
                for (index, vertex) in sorted.enumerated() { pos[vertex] = index }
            }
            let found = crossings(ranks, pos, down)
            if found < fewest {
                fewest = found
                best = ranks
            }
        }
        ranks = best
        for members in ranks {
            for (index, vertex) in members.enumerated() { pos[vertex] = index }
        }

        // Positions across.
        func gap(_ a: Int, _ b: Int) -> CGFloat {
            switch (kind[a], kind[b]) {
            case (.node, .node): style.nodeGap
            case (.placeholder, .placeholder): style.placeholderGap
            default: style.mixedGap
            }
        }
        func separation(_ a: Int, _ b: Int) -> CGFloat {
            across[a] / 2 + beside[a] + gap(a, b) + across[b] / 2
        }
        func weight(_ a: Int, _ b: Int) -> CGFloat {
            switch (kind[a], kind[b]) {
            case (.placeholder, .placeholder): style.straightness
            case (.node, .node): 1
            default: 2
            }
        }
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
        let left = (0..<count).map { x[$0] - across[$0] / 2 }.min() ?? 0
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
        for r in 0..<top {
            var travel: CGFloat = 0
            for a in ranks[r] {
                for b in down[a] { travel = max(travel, abs(x[a] - x[b])) }
            }
            rankTop[r + 1] = rankTop[r] + thickness[r] + min(maxLayerGap, max(layerGap, travel * 0.3))
        }
        let height = rankTop[top] + thickness[top]
        let y = (0..<count).map { rankTop[rank[$0]] + thickness[rank[$0]] / 2 }

        // Ports: a node's edges leave its far side and enter its near side
        // apart, in the order of their other ends.
        func port(_ vertex: Int, _ offset: CGFloat, far: Bool) -> CGPoint {
            let reach = nodes[vertex].outline.reachAlong(offset, half: CGSize(width: along[vertex] / 2,
                                                                             height: across[vertex] / 2))
            return CGPoint(x: x[vertex] + offset, y: y[vertex] + (far ? reach : -reach))
        }
        // Edges between the same two vertices share their other end, so
        // ports are kept per edge.
        var outPort = [CGFloat](repeating: 0, count: edges.count)
        var inPort = [CGFloat](repeating: 0, count: edges.count)
        var leaving = [[Int]](repeating: [], count: n)
        var entering = [[Int]](repeating: [], count: n)
        for (index, chain) in chains.enumerated() {
            leaving[chain[0]].append(index)
            entering[chain[chain.count - 1]].append(index)
        }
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

        var routes: [[CGPoint]] = []
        var labels: [CGPoint?] = []
        for (index, chain) in chains.enumerated() {
            let start = port(chain[0], outPort[index], far: true)
            let end = port(chain[chain.count - 1], inPort[index], far: false)
            let inner = Array(chain.dropFirst().dropLast())
            // A long edge runs through its placeholders only where it must
            // turn: one that the curve between its neighbors' waypoints
            // passes within half the spacing between placeholders of, all
            // the way through its rank, is passed by, so the edge doesn't
            // wobble at every layer. Its text's placeholder is always kept.
            var kept = Set<Int>()
            func keep(_ from: Int, _ to: Int, _ a: CGPoint, _ b: CGPoint) {
                guard from < to else { return }
                var farthest = -1
                var most: CGFloat = 0
                for at in from..<to {
                    let vertex = inner[at]
                    var off = CGFloat.infinity
                    if vertex != labelVertex[index] {
                        let r = rank[vertex]
                        off = 0
                        for along in [rankTop[r], rankTop[r] + thickness[r] / 2, rankTop[r] + thickness[r]] {
                            off = max(off, abs(Self.curveX(from: a, to: b, at: along) - x[vertex]))
                        }
                    }
                    if off > most {
                        most = off
                        farthest = at
                    }
                }
                guard farthest >= 0, most > style.placeholderGap / 2 else { return }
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
        return Placed(centers: (0..<n).map { CGPoint(x: x[$0], y: y[$0]) }, routes: routes, labels: labels,
                      size: CGSize(width: width, height: height), crossings: fewest)
    }

    /// Where across the flow the curve from a to b that leaves and arrives
    /// along the flow, as edges are drawn, is when it's along at y.
    static func curveX(from a: CGPoint, to b: CGPoint, at y: CGFloat) -> CGFloat {
        let h = b.y - a.y
        guard h > 0 else { return a.x }
        // Its controls are half way along, above and below its ends, so
        // along it runs a + h(1.5t - 1.5t² + t³), which only increases.
        let target = min(1, max(0, (y - a.y) / h))
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<24 {
            let t = (low + high) / 2
            if 1.5 * t - 1.5 * t * t + t * t * t < target { low = t } else { high = t }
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

    /// Each node's layer: one past its deepest predecessor, with a source
    /// moved down to sit just above its nearest successor.
    static func layers(_ count: Int, _ ends: [(Int, Int)]) -> [Int] {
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
        for node in 0..<count where predecessors[node].isEmpty && !successors[node].isEmpty {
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
