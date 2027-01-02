import Foundation
import KitMermaid
import Testing

/// A picked part goes by its kind and the words drawn on it.
struct PartNameTests {
    static let named: [(source: String, part: Part, name: String)] = [
        ("flowchart TD\nA{Valid?} -- no --> B[Save<br/>draft]", Part(.node, 1), "Node · Save draft"),
        ("flowchart TD\nA{Valid?} -- no --> B[Save]", Part(.edge, 0), "Edge · Valid? → Save"),
        ("flowchart TD\nA <--> B", Part(.edge, 0), "Edge · A ↔ B"),
        ("flowchart TD\nsubgraph one [Server side]\nA --> B\nend\nC --> one", Part(.subgraph, 0), "Group · Server side"),
        ("flowchart TD\nsubgraph one [Server side]\nA --> B\nend\nC --> one", Part(.edge, 1), "Edge · C → Server side"),
        ("sequenceDiagram\nactor U as User\nU->>S: Send it\nS-->>U:\nNote over S: Waits", Part(.participant, 0), "Actor · User"),
        ("sequenceDiagram\nactor U as User\nU->>S: Send it\nNote over S: Waits", Part(.message, 0), "Message · Send it"),
        ("sequenceDiagram\nactor U as User\nU->>S: Send it\nNote over S: Waits", Part(.note, 1), "Note · Waits"),
        ("sequenceDiagram\nloop Every minute\nA->>B: Ping\nend", Part(.block, 0), "Block · loop Every minute"),
        ("stateDiagram-v2\n[*] --> Draft\nDraft --> Sending: Return", Part(.state, 2), "State · Sending"),
        ("stateDiagram-v2\n[*] --> Draft\nDraft --> Sending: Return", Part(.state, 0), "Start"),
        ("stateDiagram-v2\n[*] --> Draft\nDraft --> Sending: Return", Part(.transition, 0), "Transition · Start → Draft"),
        ("erDiagram\nUSER ||--o{ ORDER : places", Part(.node, 1), "Entity · ORDER"),
        ("erDiagram\nUSER ||--o{ ORDER : places", Part(.edge, 0), "Relationship · USER – ORDER"),
        ("classDiagram\nAnimal <|-- Dog", Part(.node, 1), "Class · Dog"),
        ("classDiagram\nAnimal <|-- Dog", Part(.edge, 0), "Relationship · Animal – Dog"),
        ("mindmap\n  Root\n    Branch", Part(.node, 1), "Node · Branch"),
        ("pie\n\"Cats\" : 3\n\"Dogs\" : 5", Part(.node, 1), "Slice · Dogs"),
        ("timeline\n2024 : Shipped", Part(.node, 0), "Period · 2024"),
        ("timeline\n2024 : Shipped", Part(.note, 0), "Event · Shipped"),
    ]

    @Test(arguments: named.indices)
    func aPartGoesByItsKindAndWords(_ index: Int) throws {
        let (source, part, name) = Self.named[index]
        #expect(try DiagramAnnotationText.name(source, part) == name)
    }

    /// A sentence names it by the words alone; a part without any, by kind.
    @Test func wordsLeaveOutTheKind() throws {
        let source = "stateDiagram-v2\n[*] --> Draft"
        #expect(try DiagramAnnotationText.words(source, Part(.state, 1)) == "Draft")
        #expect(try DiagramAnnotationText.words(source, Part(.state, 0)) == "Start")
    }

    @Test func aPartTheDiagramLacksHasNone() {
        #expect(throws: NotDrawn.self) { try DiagramAnnotationText.name("flowchart TD\nA --> B", Part(.node, 9)) }
    }
}
