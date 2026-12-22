import Foundation

// The graph a flowchart's parser reads, ported from the reference in
// `apps/cli/tui/mermaid/layers.ard`, whose layered drawing the terminal
// shows. The Apple clients lay the graph out as a graphic (ADR 0092).

enum Layers {
    /// The direction a graph flows: layers stack down, up, right, or left.
    enum Flow { case down, up, right, left }

    enum Shape { case box, round, stadium, circle, database, decision }

    enum Stroke: Int { case solid = 0, dotted = 1, thick = 2 }

    enum Head: Int { case arrow = 0, cross = 1, circle = 2, none = 3 }

    struct Node {
        var id: String
        var text: String
        var shape: Shape
    }

    struct Edge {
        var from: Int
        var to: Int
        var stroke: Stroke
        var head: Head
        var tail: Head = .none
        /// The edge's text, or empty.
        var label: String
    }
}
