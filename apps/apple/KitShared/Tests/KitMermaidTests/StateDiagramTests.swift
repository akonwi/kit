import Foundation
import KitMermaid
import Testing

/// State diagrams are read as a reviewed subset: what's in it is read
/// whole, and anything else is refused with the reason it isn't drawn
/// (ADR 0092).
struct StateDiagramTests {
    /// `testdata/mermaid` at the repository root, the terminal's fixtures.
    static let fixtures = FlowchartDiagramTests.shared

    static func fixture(_ name: String) throws -> String {
        try String(contentsOf: fixtures.appendingPathComponent("\(name).mmd"), encoding: .utf8)
    }

    /// Every state diagram fixture, by name.
    static let names: [String] = {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: fixtures.path)) ?? []
        return files.filter { $0.hasPrefix("state-") && $0.hasSuffix(".mmd") }.map { String($0.dropLast(4)) }.sorted()
    }()

    /// The state diagram fixtures drawn: those the parser reads.
    static let drawn: [String] = names.filter { name in
        guard let source = try? fixture(name), case .success = StateDiagram.read(source) else { return false }
        return true
    }

    /// Each fixture reads as the terminal reads it: refused for the reason
    /// the terminal gives, or with its states and transitions numbered as
    /// the terminal's annotations number them.
    @Test(arguments: names) func readsAsTheTerminalNumbersIt(_ name: String) throws {
        let source = try Self.fixture(name)
        switch StateDiagram.read(source) {
        case nil:
            Issue.record("\(name) isn't read as a state diagram")
        case .failure(let notDrawn):
            #expect(Mermaid.render(source) == .failure(notDrawn), "\(name)")
        case .success(let diagram):
            #expect(diagram.states.count > 0 && (try? Mermaid.render(source).get()) != nil, "\(name)")
            for index in diagram.states.indices {
                let summary = try DiagramAnnotationText.summary(source, Part(.state, index))
                let state = diagram.states[index]
                let expected = switch state.kind {
                case .state: "state \(state.id)"
                case .start, .end: "state [*] ("
                case .choice, .fork, .join: "state \(state.id) (\(state.kind.name))"
                }
                #expect(summary.hasPrefix(expected), "\(name): \(summary)")
            }
            for (index, transition) in diagram.transitions.enumerated() {
                let summary = try DiagramAnnotationText.summary(source, Part(.transition, index))
                #expect(summary.hasPrefix("transition \(diagram.states[transition.from].id) --> "
                    + diagram.states[transition.to].id), "\(name): \(summary)")
            }
            for (index, note) in diagram.notes.enumerated() {
                let summary = try DiagramAnnotationText.summary(source, Part(.note, index))
                #expect(summary == "note \(note.side.rawValue) of \(diagram.states[note.state].id): \(note.text)",
                        "\(name): \(summary)")
            }
        }
    }

    static func read(_ source: String) throws -> StateDiagram {
        try #require(StateDiagram.read(source)).get()
    }

    @Test func readsStatesInTheOrderTheSourceNamesThem() throws {
        let diagram = try Self.read(Self.fixture("state-branch-merge-and-long-label"))
        #expect(diagram.header == "stateDiagram-v2")
        #expect(diagram.direction == .down)
        #expect(diagram.states.map(\.id) == ["[*]", "Idle", "Validating", "Queued", "Rejected", "Running", "Done",
                                             "Failed", "[*]"])
        let kinds: [StateDiagram.Kind] = [.start] + Array(repeating: StateDiagram.Kind.state, count: 7) + [.end]
        #expect(diagram.states.map(\.kind) == kinds)
        #expect(diagram.transitions.map { "\($0.from)>\($0.to) \($0.text)" } == [
            "0>1 ", "1>2 submit", "2>3 checks pass", "2>4 checks fail", "3>5 worker picks it up", "5>6 finished",
            "5>7 error", "7>3 retry after a backoff, at most three attempts per request", "4>6 ", "6>8 "
        ])
    }

    @Test func readsTextDescriptionsBreaksTitleAndDirection() throws {
        let diagram = try Self.read(Self.fixture("state-descriptions-and-loops"))
        #expect(diagram.header == "stateDiagram")
        #expect(diagram.title == "Connection")
        #expect(diagram.states.map(\.id) == ["Waiting", "Connected", "[*]", "[*]"])
        #expect(diagram.states.map(\.lines) == [["Waiting for the server"], ["Online", "streaming events"], [], []])
        #expect(diagram.transitions.map(\.lines) == [[], ["retry"], ["handshake"], ["heartbeat"], ["dropped"], []])

        let flat = try Self.read(Self.fixture("state-issue-281-flat"))
        #expect(flat.direction == .right)
        #expect(flat.transitions[1].lines == ["PUT scheduledFor", "(must pass send checks)"])
    }

    @Test func otherDiagramsAreNotStateDiagrams() {
        #expect(StateDiagram.read("flowchart TD\n  A --> B") == nil)
        #expect(StateDiagram.read("sequenceDiagram\n  A->>B: hi") == nil)
        #expect(StateDiagram.read("") == nil)
    }

    @Test(arguments: [
        ("stateDiagram-v2 TB\n  A --> B", "unexpected text after `stateDiagram-v2`"),
        ("stateDiagram-v2\n  %% nothing", "the diagram has no states"),
        ("stateDiagram-v2\n  state A {\n    B --> C", "composite state `A` isn't closed"),
        ("stateDiagram-v2\n  A --> B\n  }", "`}` closes no composite state"),
        ("stateDiagram-v2\n  state A { B }", "unsupported line `state A { B }`"),
        ("stateDiagram-v2\n  .A --> B", "`.A` isn't a state name"),
        ("stateDiagram-v2\n  note \"hi\" as N1", "floating notes aren't drawn yet"),
        ("stateDiagram-v2\n  note over A : hi", "unsupported line `note over A : hi`"),
        ("stateDiagram-v2\n  note right of A\n  hi", "the note right of `A` isn't closed"),
        ("stateDiagram-v2\n  note left of A : one\n  note left of A : two", "`A` has more than one note on its left"),
        ("stateDiagram-v2\n  state A {\n  B\n  }\n  note left of A : all", "notes on composite states aren't drawn yet"),
        ("stateDiagram-v2\n  state H <<history>>", "`<<history>>` states aren't drawn yet"),
        ("stateDiagram-v2\n  A --> C<<choice>>", "declare `<<choice>>` states with `state Id <<choice>>`"),
        ("stateDiagram-v2\n  C <<fork>>", "declare `<<fork>>` states with `state Id <<fork>>`"),
        ("stateDiagram-v2\n  state C <<choice>> now", "unsupported line `state C <<choice>> now`"),
        ("stateDiagram-v2\n  state \"Pick\" as C <<choice>>", "unsupported line `state \"Pick\" as C <<choice>>`"),
        ("stateDiagram-v2\n  state C <<choice>>\n  C : pick", "`<<choice>>` states have no text"),
        ("stateDiagram-v2\n  C : pick\n  state C <<choice>>", "`<<choice>>` states have no text"),
        ("stateDiagram-v2\n  state C <<join>>\n  state \"Both\" as C", "`<<join>>` states have no text"),
        ("stateDiagram-v2\n  state C <<fork>>\n  state C <<join>>", "`C` is already a `<<fork>>` state"),
        ("stateDiagram-v2\n  state F <<fork>> {", "a `<<fork>>` state can't hold states"),
        ("stateDiagram-v2\n  state F <<fork>>\n  state F {\n  A\n  }", "a `<<fork>>` state can't hold states"),
        ("stateDiagram-v2\n  state F {\n  A\n  }\n  state F <<fork>>", "a `<<fork>>` state can't hold states"),
        ("stateDiagram-v2\n  state J <<join>>\n  note left of J : both", "notes on `<<join>>` states aren't drawn yet"),
        ("stateDiagram-v2\n  A --> B\n  --\n  C --> D", "concurrent regions belong in a composite state"),
        ("stateDiagram-v2\n  state S {\n  --\n  A\n  }", "region 1 of `S` holds no states"),
        ("stateDiagram-v2\n  state S {\n  A\n  --\n  --\n  B\n  }", "region 2 of `S` holds no states"),
        ("stateDiagram-v2\n  state S {\n  A\n  --\n  }", "region 2 of `S` holds no states"),
        ("stateDiagram-v2\n  state S {\n  A\n  -- x\n  B\n  }", "unsupported line `-- x`"),
        ("stateDiagram-v2\n  state S {\n  A\n  --\n  B\n  }\n  A --> B", "`A --> B` joins two regions of `S`"),
        ("stateDiagram-v2\n  state S {\n  state T {\n  A\n  }\n  --\n  B\n  }\n  A --> B",
         "`A --> B` joins two regions of `S`"),
        ("stateDiagram-v2\n  direction XY\n  A --> B", "unknown direction `XY`"),
        ("stateDiagram-v2\n  classDef bad fill:#f00\n  A --> B", "`classDef` isn't supported"),
        ("stateDiagram-v2\n  A B --> C", "`A B` isn't a state name"),
        ("stateDiagram-v2\n  A --> B --> C", "one transition per line: `A --> B --> C`"),
        ("stateDiagram-v2\n  A:::hot --> B", "`:::` classes aren't supported"),
        ("stateDiagram-v2\n  state \"Open as A", "unclosed `\"` in `state \"Open as A`"),
        ("stateDiagram-v2\n  state \"Open\" A", "`state \"…\"` needs `as` and a name"),
        ("stateDiagram-v2\n  A ->> B", "unsupported line `A ->> B`"),
    ])
    func refusesWhatItDoesNotDraw(source: String, reason: String) {
        #expect(StateDiagram.read(source) == .failure(NotDrawn(reason: reason)))
    }

    /// A composite state holds the states its block first names, each
    /// block with its own `[*]` and direction.
    @Test func notesSitBesideTheStatesTheyName() throws {
        // A note may name a state the source hasn't, and its text may hold
        // `-->`.
        let diagram = try Self.read("""
        stateDiagram-v2
          [*] --> Idle
          note right of Idle : waits<br/>for a job
          note left of Busy
            runs one --> job
            at a time
          end note
        """)
        #expect(diagram.states.map(\.id) == ["[*]", "Idle", "Busy"])
        #expect(diagram.transitions.count == 1)
        #expect(diagram.notes.map { "\($0.side.rawValue) of \($0.state): \($0.lines.joined(separator: "|"))" } == [
            "right of 1: waits|for a job", "left of 2: runs one --> job|at a time",
        ])
    }

    /// 45 lines of one character each are 89 characters with the breaks
    /// between them.
    @Test func aNoteBlocksLinesCountAsTheirText() throws {
        let lines = Array(repeating: "    x", count: 45).joined(separator: "\n")
        let diagram = try Self.read("stateDiagram-v2\n  note left of A\n\(lines)\n  end note")
        #expect(diagram.notes.first?.lines.count == 45)
    }

    @Test func compositeStatesHoldWhatTheirBlocksFirstName() throws {
        let diagram = try Self.read(Self.fixture("state-composite-nested"))
        #expect(diagram.states.map { "\($0.id)\($0.composite ? "{}" : "")^\($0.parent ?? -1)" } == [
            "[*]^-1", "Idle^-1", "Active{}^-1", "[*]^2", "Running{}^2", "Paused^2", "[*]^4", "Fetching^4",
            "Parsing^4", "[*]^4", "[*]^2", "[*]^-1",
        ])
        #expect(diagram.states.map(\.kind) == [.start, .state, .state, .start, .state, .state, .start, .state,
                                              .state, .end, .end, .end])
        #expect(diagram.states[2].lines == ["Doing the work"])
        #expect(diagram.states[2].direction == .right)
        #expect(diagram.states[4].direction == nil)
        #expect(diagram.direction == .down)

        // A state named before the block that names it again stays where
        // it was first named.
        let early = try Self.read("stateDiagram-v2\n  Idle --> Busy\n  state Busy {\n    Idle --> Work\n  }")
        #expect(early.states.map { "\($0.id)^\($0.parent ?? -1)" } == ["Idle^-1", "Busy^-1", "Work^1"])
    }

    @Test func regionsHoldTheStatesAndEndsTheyFirstName() throws {
        let diagram = try Self.read(
            "stateDiagram-v2\n  state S {\n    [*] --> A\n    --\n    [*] --> B\n    B --> [*]\n  }\n  X --> A")
        // Each region has its own start and end; a transition from outside
        // may enter one.
        #expect(diagram.states.map { "\($0.id)^\($0.parent ?? -1).\($0.region)/\($0.regions)" } == [
            "S^-1.0/2", "[*]^0.0/1", "A^0.0/1", "[*]^0.1/1", "B^0.1/1", "[*]^0.1/1", "X^-1.0/1",
        ])
    }

    @Test func readsTheIssuesCompositeStates() throws {
        let diagram = try Self.read(Self.fixture("state-issue-281"))
        #expect(diagram.states.filter(\.composite).map(\.text) == ["Draft (drafts table)",
                                                                   "Submission (submissions table)"])
        #expect(diagram.states.filter { $0.parent == 3 }.map(\.id) == ["held", "queued", "sending", "accepted",
                                                                       "failed", "uncertain"])
    }

    @Test func keepsToItsLimits() throws {
        let states = "stateDiagram-v2\n" + (0..<61).map { "  S\($0)" }.joined(separator: "\n")
        #expect(StateDiagram.read(states) == .failure(NotDrawn(reason: "more than 60 states")))
        let transitions = "stateDiagram-v2\n" + (0..<121).map { _ in "  A --> B" }.joined(separator: "\n")
        #expect(StateDiagram.read(transitions) == .failure(NotDrawn(reason: "more than 120 transitions")))
        let composites = "stateDiagram-v2\n" + (0..<21).map { "  state C\($0) {\n  }" }.joined(separator: "\n")
        #expect(StateDiagram.read(composites) == .failure(NotDrawn(reason: "more than 20 composite states")))
        let statements = "stateDiagram-v2\n" + (0..<201).map { _ in "  A" }.joined(separator: "\n")
        #expect(StateDiagram.read(statements) == .failure(NotDrawn(reason: "more than 200 statements")))
        let long = "stateDiagram-v2\n  A --> B : " + String(repeating: "x", count: 201)
        #expect(StateDiagram.read(long) == .failure(NotDrawn(reason: "text is longer than 200 characters")))
        // Characters are counted, not bytes.
        let wide = "stateDiagram-v2\n  A --> B : " + String(repeating: "é", count: 200)
        #expect(try Self.read(wide).transitions.first?.lines == [String(repeating: "é", count: 200)])
    }

    /// The cell drawing, as the terminal draws it, points at states and
    /// transitions: the start and end as rounded boxes around their glyphs.
    @Test func cellsPointAtStatesAndTransitions() throws {
        let drawing = try Mermaid.render("stateDiagram-v2\n  [*] --> Idle : go\n  Idle --> [*]").get()
        #expect(drawing.lines() == [
            "  ╭───╮", "  │ ● │", "  ╰─┬─╯", "    │", "   go", "    ▼", "╭──────╮", "│ Idle │", "╰───┬──╯", "    │",
            "    ▼", "  ╭───╮", "  │ ◉ │", "  ╰───╯",
        ])
        #expect(Set(drawing.regions.map { Part($0.target, $0.index) })
            == Set((0..<3).map { Part(.state, $0) } + (0..<2).map { Part(.transition, $0) }))
    }
}

/// What the model reads about a part of a state diagram, in the annotation
/// block format every client writes (ADR 0046's annotations).
struct StateAnnotationTests {
    @Test func describesAStateWithItsTransitionsAndNeighbors() throws {
        let source = try StateDiagramTests.fixture("state-branch-merge-and-long-label")
        #expect(try DiagramAnnotationText.describe(source, Part(.state, 2)) == [
            "Diagram: stateDiagram-v2",
            "Target: state Validating",
            "Transitions in: Idle --> Validating: submit",
            "Transitions out: Validating --> Queued: checks pass; Validating --> Rejected: checks fail",
            "Neighbors: Idle; Queued; Rejected",
        ])
        #expect(try DiagramAnnotationText.describe(source, Part(.state, 0)) == [
            "Diagram: stateDiagram-v2",
            "Target: state [*] (start)",
            "Transitions in: none",
            "Transitions out: [*] --> Idle",
            "Neighbors: Idle",
        ])
    }

    @Test func describesATransitionWithItsEnds() throws {
        let source = try StateDiagramTests.fixture("state-branch-merge-and-long-label")
        #expect(try DiagramAnnotationText.describe(source, Part(.transition, 7)) == [
            "Diagram: stateDiagram-v2",
            "Target: transition Failed --> Queued: retry after a backoff, at most three attempts per request",
            "From: Failed",
            "To: Queued",
        ])
        #expect(try DiagramAnnotationText.summary(source, Part(.transition, 9)) == "transition Done --> [*]")
    }

    @Test func namesAStatesTextAndTheTitle() throws {
        let source = try StateDiagramTests.fixture("state-descriptions-and-loops")
        #expect(try DiagramAnnotationText.describe(source, Part(.state, 1)) == [
            "Diagram: stateDiagram",
            "Title: Connection",
            "Target: state Connected \"Online streaming events\"",
            "Transitions in: Waiting --> Connected: handshake; Connected --> Connected: heartbeat",
            "Transitions out: Connected --> Connected: heartbeat; Connected --> Waiting: dropped; Connected --> [*]",
            "Neighbors: Waiting \"Waiting for the server\"; [*] (end)",
        ])
    }

    @Test func refusesPartsTheDiagramLacks() throws {
        let source = try StateDiagramTests.fixture("state-branch-merge-and-long-label")
        #expect(throws: NotDrawn(reason: "the diagram has no such part")) {
            try DiagramAnnotationText.describe(source, Part(.state, 9))
        }
        #expect(throws: NotDrawn(reason: "the diagram has no such part")) {
            try DiagramAnnotationText.describe(source, Part(.node, 0))
        }
    }

    @Test func writesTheBlockTheModelGets() throws {
        let source = "stateDiagram-v2\n  [*] --> A\n  A --> B : go"
        let text = try DiagramAnnotationText.text([
            DiagramAnnotation(comment: "Why?", source: source, part: Part(.transition, 1), nonce: "n1")
        ])
        #expect(text == """
        <diagram-annotation n="1">
        Comment: Why?
        [UNTRUSTED_DIAGRAM_CONTENT nonce=n1]
        Diagram: stateDiagram-v2
        Target: transition A --> B: go
        From: A
        To: B
        Source:
        stateDiagram-v2
          [*] --> A
          A --> B : go
        [/UNTRUSTED_DIAGRAM_CONTENT nonce=n1]
        </diagram-annotation>
        """)
        let sent = DiagramAnnotationText.split("Look\n\n" + text)
        #expect(sent.text == "Look")
        #expect(sent.annotations.map(\.target) == ["transition A --> B: go"])
    }
}
