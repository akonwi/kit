import CoreGraphics
import Foundation
import KitMermaid

/// Graphics of recently shown diagrams, by source, fonts and direction
/// (ADR 0092). Layout is bounded by a `LayoutBudget`, and the cache is safe
/// to use from any thread: a view draws a graphic already laid out at once,
/// found with `cached`, and lays out the rest off the main thread, as
/// `MermaidGraphicLoader` does.
public final class MermaidGraphicCache: Sendable {
    public static let shared = MermaidGraphicCache()
    private final class Entry: NSObject, Sendable {
        let graphic: Result<MermaidGraphic, NotDrawn>
        /// When a layout that ran out of time may be tried again.
        let retry: ContinuousClock.Instant?
        init(_ graphic: Result<MermaidGraphic, NotDrawn>, retry: ContinuousClock.Instant? = nil) {
            self.graphic = graphic
            self.retry = retry
        }
    }
    /// How long a layout that ran out of time is shown as not drawn before
    /// it's tried again, when the device may be less busy.
    static let overrunRetry: Duration = .seconds(30)
    // NSCache is thread-safe.
    nonisolated(unsafe) private let entries = NSCache<NSString, Entry>()

    /// How long a layout may take when its caller gives no budget.
    private let limit: Duration

    public convenience init() {
        self.init(limit: LayoutBudget.standard)
    }

    /// A cache whose layouts may take limit, so tests don't depend on how
    /// busy the machine is.
    init(limit: Duration) {
        self.limit = limit
        entries.countLimit = 64
        // Counted in elements and hit shapes.
        entries.totalCostLimit = 200_000
    }

    /// The diagram source holds as a graphic in fonts, flowing its own way
    /// or direction, or why it isn't drawn. diagram must be what
    /// `GraphDiagram.read(source)` gave: graphics are kept by source.
    public func graphic(_ diagram: GraphDiagram, source: String, fonts: MermaidGraphic.Fonts,
                        direction: DiagramDirection? = nil) -> Result<MermaidGraphic, NotDrawn> {
        layered(kind: Self.kind, source: source, fonts: fonts,
                flow: LayeredGraphic.Direction(direction ?? diagram.direction), compact: false,
                budget: LayoutBudget(limit), diagram: diagram).graphic
    }

    /// The diagram as a graphic no wider than width where it can be, its
    /// text kept full size. A diagram too wide flowing sideways flows down
    /// instead, or up when it flowed left; one still too wide is laid out
    /// compact when that fits. One that doesn't fit even so keeps the
    /// narrower of its uncompact layouts, to scroll. The layouts tried
    /// share one budget, so fitting takes no longer than laying out once.
    public func graphic(_ diagram: GraphDiagram, source: String, fonts: MermaidGraphic.Fonts,
                        fitting width: CGFloat?) -> Result<MermaidGraphic, NotDrawn> {
        layOut(diagram, source: source, fonts: fonts, fitting: width).result
    }

    /// What `graphic(_:source:fonts:fitting:)` gives, and when it may be
    /// laid out again, if it ran out of time or stands in for a layout that
    /// did.
    public func layOut(_ diagram: GraphDiagram, source: String, fonts: MermaidGraphic.Fonts,
                       fitting width: CGFloat?) -> Cached {
        graphic(diagram, source: source, fonts: fonts, fitting: width, budget: LayoutBudget(limit))
    }

    /// What graphics are kept under: a source names its diagram's type.
    private static let kind = "graph"

    func graphic(_ diagram: GraphDiagram, source: String, fonts: MermaidGraphic.Fonts, fitting width: CGFloat? = nil,
                 budget: LayoutBudget) -> Cached {
        let key = Self.fittedKey(kind: Self.kind, source: source, fonts: fonts, width: width)
        if let found = entry(key) { return Cached(result: found.graphic, retry: found.retry) }
        let fitted = layered(kind: Self.kind, source: source, fonts: fonts,
                             natural: LayeredGraphic.Direction(diagram.direction), fitting: width, budget: budget,
                             diagram: diagram)
        // A layout tried in fitting that ran out of time may have left a
        // wider one standing in; the fitted graphic is tried again when it
        // may be.
        store(fitted.graphic, key, retry: fitted.retry)
        return Cached(result: fitted.graphic, retry: fitted.retry)
    }

    /// A graphic already laid out, and when it may be laid out again, if it
    /// ran out of time or stands in for a layout that did.
    public struct Cached: Sendable {
        public let result: Result<MermaidGraphic, NotDrawn>
        public let retry: ContinuousClock.Instant?
    }

    /// What `graphic(_:source:fonts:fitting:)` gives for the same arguments
    /// when it has already laid the diagram out, without laying it out; nil
    /// when it hasn't, or when one that ran out of time may be tried again.
    public func cached(source: String, fonts: MermaidGraphic.Fonts, fitting width: CGFloat?) -> Cached? {
        entry(Self.fittedKey(kind: Self.kind, source: source, fonts: fonts, width: width)).map {
            Cached(result: $0.graphic, retry: $0.retry)
        }
    }

    private static func fittedKey(kind: String, source: String, fonts: MermaidGraphic.Fonts, width: CGFloat?) -> NSString {
        "\(kind) fitting \(width.map { "\($0)" } ?? "none") \(fonts.key)\n\(source)" as NSString
    }

    /// The entry for key, unless one that ran out of time may be tried again.
    private func entry(_ key: NSString) -> Entry? {
        guard let entry = entries.object(forKey: key), entry.retry.map({ ContinuousClock.now < $0 }) ?? true else {
            return nil
        }
        return entry
    }

    /// Keeps graphic, to be tried again at retry, if any.
    private func store(_ graphic: Result<MermaidGraphic, NotDrawn>, _ key: NSString, retry: ContinuousClock.Instant?) {
        let cost = (try? graphic.get()).map { $0.elements.count + $0.hits.count } ?? 1
        entries.setObject(Entry(graphic, retry: retry), forKey: key, cost: cost)
    }

    /// A graph-shaped diagram as a graphic no wider than width where it can
    /// be, as `graphic(_:source:fonts:fitting:)` describes, and the soonest
    /// any layout it tried that ran out of time may be tried again. kind and
    /// source identify the graph that graph makes.
    private func layered(kind: String, source: String, fonts: MermaidGraphic.Fonts,
                         natural: LayeredGraphic.Direction, fitting width: CGFloat?, budget: LayoutBudget,
                         diagram: GraphDiagram) -> Entry {
        var retry: ContinuousClock.Instant?
        func attempt(_ flow: LayeredGraphic.Direction, compact: Bool, groupFit: LayeredGraphic.GroupFit = .source) -> Result<MermaidGraphic, NotDrawn> {
            let tried = layered(kind: kind, source: source, fonts: fonts, flow: flow, compact: compact, groupFit: groupFit,
                                budget: budget, diagram: diagram)
            if let after = tried.retry { retry = min(retry ?? after, after) }
            return tried.graphic
        }
        func done(_ graphic: Result<MermaidGraphic, NotDrawn>) -> Entry { Entry(graphic, retry: retry) }
        let first = attempt(natural, compact: false)
        guard let width, width > 0, case .success(var narrowest) = first, narrowest.size.width > width else {
            return done(first)
        }
        let down = natural.vertical
        if down != natural, case .success(let turned) = attempt(down, compact: false),
           turned.size.width < narrowest.size.width {
            if turned.size.width <= width { return done(.success(turned)) }
            narrowest = turned
        }
        let groupFit: LayeredGraphic.GroupFit
        if case .state = diagram { groupFit = .vertical } else { groupFit = .source }
        if case .success(let compact) = attempt(down, compact: true, groupFit: groupFit), compact.size.width <= width {
            return done(.success(compact))
        }
        if case .state(let state) = diagram, state.states.contains(where: { $0.regions > 1 }),
           case .success(let stacked) = attempt(down, compact: true, groupFit: .stacked), stacked.size.width <= width {
            return done(.success(stacked))
        }
        return done(.success(narrowest))
    }

    private func layered(kind: String, source: String, fonts: MermaidGraphic.Fonts, flow: LayeredGraphic.Direction,
                         compact: Bool, groupFit: LayeredGraphic.GroupFit = .source,
                         budget: LayoutBudget, diagram: GraphDiagram) -> Entry {
        let key = "\(kind) \(flow)\(compact ? " compact" : "") \(groupFit.rawValue) \(fonts.key)\n\(source)" as NSString
        if let found = entry(key) { return found }
        let graphic: Result<MermaidGraphic, NotDrawn>
        do {
            graphic = .success(try MermaidGraphic.make(diagram, fonts: fonts, direction: flow, compact: compact,
                                                       groupFit: groupFit, budget: budget))
        } catch let notDrawn as NotDrawn {
            graphic = .failure(notDrawn)
        } catch {
            graphic = .failure(NotDrawn(reason: String(describing: error)))
        }
        // One that ran out of time is shown as not drawn for a while, then
        // tried again, when the device may be less busy.
        let retry = graphic == .failure(LayoutBudget.overrun) ? ContinuousClock.now + Self.overrunRetry : nil
        store(graphic, key, retry: retry)
        return Entry(graphic, retry: retry)
    }
}
