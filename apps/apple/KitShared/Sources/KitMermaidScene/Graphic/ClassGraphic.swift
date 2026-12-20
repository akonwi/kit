import KitMermaid

/// Projects class boxes and relationship markers onto the layered graph.
enum ClassGraphic {
    static func graph(_ diagram: ClassDiagram) -> LayeredGraphic.Graph {
        let nodes = diagram.classes.enumerated().map { index, item in
            LayeredGraphic.Node(shape: .box(radius: FlowchartGraphic.boxRadius), lines: [item.label],
                                part: Part(.node, index), group: nil,
                                sections: [item.attributes, item.methods].filter { !$0.isEmpty })
        }
        let edges = diagram.relations.enumerated().map { index, relation in
            LayeredGraphic.Edge(from: relation.from, to: relation.to, lines: relation.label.isEmpty ? [] : [relation.label],
                                part: Part(.edge, index), stroke: relation.connector.contains("..") ? .dotted : .solid,
                                ending: marker(relation.connector, atStart: false),
                                beginning: marker(relation.connector, atStart: true),
                                fromCount: relation.fromCount, toCount: relation.toCount)
        }
        return LayeredGraphic.Graph(nodes: nodes, edges: edges, title: diagram.title, summary: "Class diagram")
    }

    private static func marker(_ connector: String, atStart: Bool) -> MermaidGraphic.Ending {
        func matches(_ head: String, _ tail: String) -> Bool {
            atStart ? connector.hasPrefix(tail) : connector.hasSuffix(head)
        }
        if matches("|>", "<|") { return .triangle }
        if matches(">", "<") { return .open }
        if matches("*", "*") { return .filledDiamond }
        if matches("o", "o") { return .hollowDiamond }
        return .none
    }
}
