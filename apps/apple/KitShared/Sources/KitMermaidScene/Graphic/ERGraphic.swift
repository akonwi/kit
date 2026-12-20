import KitMermaid

/// Entity tables and their relationships on the shared layered graph.
enum ERGraphic {
    static func graph(_ diagram: ERDiagram) -> LayeredGraphic.Graph {
        let nodes = diagram.entities.enumerated().map { index, entity in
            LayeredGraphic.Node(shape: .box(radius: FlowchartGraphic.boxRadius), lines: [entity.id],
                                part: Part(.node, index), group: nil,
                                sections: entity.attributes.isEmpty ? [] : [entity.attributes])
        }
        let edges = diagram.relationships.enumerated().map { index, relationship in
            LayeredGraphic.Edge(from: relationship.from, to: relationship.to,
                                lines: relationship.label.isEmpty ? [] : [relationship.label],
                                part: Part(.edge, index), stroke: relationship.identifying ? .solid : .dotted,
                                ending: .cardinality(relationship.toEnd), beginning: .cardinality(relationship.fromEnd))
        }
        return LayeredGraphic.Graph(nodes: nodes, edges: edges, title: diagram.title,
                                    summary: "Entity relationship diagram")
    }
}
