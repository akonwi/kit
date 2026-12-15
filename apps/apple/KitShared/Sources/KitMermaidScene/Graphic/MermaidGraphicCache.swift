import CoreGraphics
import Foundation
import KitMermaid

/// Graphics of recently shown diagrams, by source, fonts and direction
/// (ADR 0092). Layout is bounded by a `LayoutBudget`, and the cache is safe
/// to use from any thread, so a view can draw a cached graphic at once and
/// layout can run where its caller chooses.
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

    public init() {
        entries.countLimit = 64
        // Counted in elements and hit shapes.
        entries.totalCostLimit = 200_000
    }

    /// The state diagram source holds as a graphic in fonts, flowing its
    /// own way, or why it isn't drawn. diagram must be what
    /// `StateDiagram.read(source)` gave: graphics are kept by source.
    public func state(_ diagram: StateDiagram, source: String, fonts: MermaidGraphic.Fonts,
                      direction: StateDiagram.Direction? = nil) -> Result<MermaidGraphic, NotDrawn> {
        state(diagram, source: source, fonts: fonts, flow: direction ?? diagram.direction, compact: false,
              budget: LayoutBudget())
    }

    /// The state diagram as a graphic no wider than width where it can be,
    /// its text kept full size. A diagram too wide flowing sideways flows
    /// down instead, or up when it flowed left; one still too wide is laid
    /// out compact when that fits. One that doesn't fit even so keeps the
    /// narrower of its uncompact layouts, to scroll. The layouts tried
    /// share one budget, so fitting takes no longer than laying out once.
    public func state(_ diagram: StateDiagram, source: String, fonts: MermaidGraphic.Fonts,
                      fitting width: CGFloat?) -> Result<MermaidGraphic, NotDrawn> {
        let budget = LayoutBudget()
        let natural = state(diagram, source: source, fonts: fonts, flow: diagram.direction, compact: false,
                            budget: budget)
        guard let width, width > 0, case .success(var narrowest) = natural, narrowest.size.width > width else {
            return natural
        }
        let down: StateDiagram.Direction = switch diagram.direction {
        case .left: .up
        case .right: .down
        default: diagram.direction
        }
        if down != diagram.direction,
           case .success(let turned) = state(diagram, source: source, fonts: fonts, flow: down, compact: false,
                                             budget: budget),
           turned.size.width < narrowest.size.width {
            if turned.size.width <= width { return .success(turned) }
            narrowest = turned
        }
        if case .success(let compact) = state(diagram, source: source, fonts: fonts, flow: down, compact: true,
                                              budget: budget),
           compact.size.width <= width {
            return .success(compact)
        }
        return .success(narrowest)
    }

    private func state(_ diagram: StateDiagram, source: String, fonts: MermaidGraphic.Fonts,
                       flow: StateDiagram.Direction, compact: Bool, budget: LayoutBudget) -> Result<MermaidGraphic, NotDrawn> {
        let key = "state \(flow)\(compact ? " compact" : "") \(fonts.key)\n\(source)" as NSString
        if let entry = entries.object(forKey: key), entry.retry.map({ ContinuousClock.now < $0 }) ?? true {
            return entry.graphic
        }
        let graphic: Result<MermaidGraphic, NotDrawn>
        do {
            graphic = .success(try StateGraphic.make(diagram, fonts: fonts, direction: flow, compact: compact,
                                                     budget: budget))
        } catch let notDrawn as NotDrawn {
            graphic = .failure(notDrawn)
        } catch {
            graphic = .failure(NotDrawn(reason: String(describing: error)))
        }
        let overran = graphic == .failure(LayoutBudget.overrun)
        let cost = (try? graphic.get()).map { $0.elements.count + $0.hits.count } ?? 1
        entries.setObject(Entry(graphic, retry: overran ? ContinuousClock.now + Self.overrunRetry : nil),
                          forKey: key, cost: cost)
        return graphic
    }
}
