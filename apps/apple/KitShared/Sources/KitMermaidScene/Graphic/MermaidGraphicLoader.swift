import KitMermaid
import SwiftUI

/// A diagram's graphic without laying it out on the main thread (ADR 0092).
/// A graphic already laid out is drawn at once. Otherwise layout runs in
/// the background, while the graphic last shown for the same diagram stays
/// drawn, such as when the width it fits changes, or pending shows until
/// there is one. A layout that ran out of time, or a stand-in left by one,
/// is laid out again once it may be tried again.
public struct MermaidGraphicLoader<Drawn: View, Failed: View, Pending: View>: View {
    let diagram: String
    let request: String
    let cached: () -> MermaidGraphicCache.Cached?
    let load: @Sendable () -> MermaidGraphicCache.Cached
    let drawn: (MermaidGraphic) -> Drawn
    let failed: (NotDrawn) -> Failed
    let pending: () -> Pending
    /// The graphic last shown here, and the diagram it was laid out for.
    @State private var shown: (diagram: String, result: Result<MermaidGraphic, NotDrawn>)?
    /// Counts the layouts that may be tried again, to lay them out again.
    @State private var retries = 0

    /// diagram names what is drawn, such as its source and fonts; request
    /// names what load lays out, such as the diagram and the width it fits.
    /// cached finds it without laying it out; load lays it out, off the main
    /// thread. Each says when a layout may be tried again, if it may.
    public init(diagram: String, request: String, cached: @escaping () -> MermaidGraphicCache.Cached?,
                load: @escaping @Sendable () -> MermaidGraphicCache.Cached,
                @ViewBuilder drawn: @escaping (MermaidGraphic) -> Drawn,
                @ViewBuilder failed: @escaping (NotDrawn) -> Failed,
                @ViewBuilder pending: @escaping () -> Pending) {
        self.diagram = diagram
        self.request = request
        self.cached = cached
        self.load = load
        self.drawn = drawn
        self.failed = failed
        self.pending = pending
    }

    public var body: some View {
        let found = cached()
        let result = found?.result ?? (shown?.diagram == diagram ? shown?.result : nil)
        Group {
            switch result {
            case .success(let graphic): drawn(graphic)
            case .failure(let notDrawn): failed(notDrawn)
            case nil: pending()
            }
        }
        .task(id: "\(retries) \(request)") {
            let laidOut: MermaidGraphicCache.Cached
            if let found {
                laidOut = found
            } else {
                let load = self.load
                laidOut = await Task.detached(priority: .userInitiated) { load() }.value
                guard !Task.isCancelled else { return }
            }
            // Kept, so the graphic stays drawn if the cache lets it go.
            shown = (diagram, laidOut.result)
            // A layout that may be tried again is, when it may.
            guard let retry = laidOut.retry else { return }
            try? await Task.sleep(until: retry, clock: .continuous)
            if !Task.isCancelled { retries += 1 }
        }
    }
}
