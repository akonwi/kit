import Foundation
import KitMermaid
import SwiftUI

/// Where a part of a drawn diagram sits in its graphic, for pointing at it
/// and showing it picked. Both apps draw it over the graphic with their own
/// colors (ADR 0046's annotations).
public struct MermaidHighlight: Equatable, Sendable {
    /// The part's boxes: a node, participant, note, message, legend, or an
    /// edge's text, each grown a little past its outline.
    public let boxes: [CGRect]
    /// The part's lines, each a straight run of the curves it's drawn with.
    public let lines: [Segment]
    /// Every box and line together, for anchoring a comment to the part.
    public let bounds: CGRect

    public struct Segment: Equatable, Sendable {
        public let from: CGPoint
        public let to: CGPoint
    }

    /// How far a box's highlight reaches past its outline, in points.
    public static let outset: CGFloat = 3

    init(boxes: [CGRect], lines: [Segment], bounds: CGRect) {
        self.boxes = boxes
        self.lines = lines
        self.bounds = bounds
    }

    /// The part's boxes as rounded rectangles.
    public var boxPath: Path {
        var path = Path()
        for box in boxes { path.addRoundedRect(in: box, cornerSize: CGSize(width: 4, height: 4)) }
        return path
    }

    /// The part's lines.
    public var linePath: Path {
        var path = Path()
        for line in lines {
            path.move(to: line.from)
            path.addLine(to: line.to)
        }
        return path
    }
}
