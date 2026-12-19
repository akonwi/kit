import Foundation

/// What a part of a diagram a person can point at stands for in its source.
/// Flowchart nodes, subgraphs, and edges are numbered in the order the parser
/// declares them; sequence participants likewise, and messages, notes, and
/// blocks by the statement that writes them, counting every statement. A
/// heading is a drawing's title, which a flowchart's subgraph section names
/// its subgraph by.
public enum Target: String, Equatable, Hashable, Sendable, CaseIterable {
    case node, subgraph, edge, participant, message, note, block, heading
    /// A state diagram's state, `[*]` included, and its transitions, numbered
    /// in the order the parser meets them.
    case state, transition
}

/// A part of a diagram, by kind and index in its source.
public struct Part: Equatable, Hashable, Sendable {
    public let target: Target
    public let index: Int

    public init(_ target: Target, _ index: Int) {
        self.target = target; self.index = index
    }
}
