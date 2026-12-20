#if canImport(AppKit)
import AppKit
import Foundation
import KitMermaid
@testable import KitMermaidScene
import SwiftUI
import Testing

/// Draws each state and flowchart fixture to PNG files for review by eye,
/// as the Mac
/// draws them: at the width the source asks for, and fitted to the cards
/// of iPhones 320 (Display Zoom), 375, 390 and 402 points wide, the width
/// checks behind the iPhone card's layout. They are Mac renderings, not an
/// iPhone's. It draws the group test graphs too, at their own size. It
/// asserts only that each one is written;
/// run it with `KIT_MERMAID_SNAPSHOTS=<dir> swift test --filter MermaidSnapshots`.
/// Set `KIT_MERMAID_SNAPSHOT_FIXTURE` to a fixture name to render only it.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["KIT_MERMAID_SNAPSHOTS"] != nil))
@MainActor struct MermaidSnapshots {
    static let fonts = MermaidGraphic.Fonts.system(size: 13)
    /// Cards: the screen less the transcript's 20-point row insets.
    static let widths: [CGFloat?] = [nil, 280, 335, 350, 362]
    static let inset: CGFloat = 14

    /// Flexoki, Kit's default theme, for the colors the apps mix their inks from.
    struct Palette {
        let dark: Bool
        let card, surface, hover, raised, border, muted, text, accent: Color

        static let light = Palette(dark: false, card: hex(0xFFFCF0), surface: hex(0xF2F0E5), hover: hex(0xE6E4D9),
                                   raised: hex(0xF2F0E5), border: hex(0xCECDC3), muted: hex(0x6F6E69),
                                   text: hex(0x100F0F), accent: hex(0x205EA6))
        static let dark = Palette(dark: true, card: hex(0x100F0F), surface: hex(0x1C1B1A), hover: hex(0x282726),
                                  raised: hex(0x1C1B1A), border: hex(0x403E3C), muted: hex(0x878580),
                                  text: hex(0xCECDC3), accent: hex(0x4385BE))

        static func hex(_ value: UInt32) -> Color {
            Color(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
        }

        /// The inks as the apps mix them (MermaidDiagramView.color).
        var inks: [MermaidGraphic.Ink: Color] {
            Dictionary(uniqueKeysWithValues: MermaidGraphic.Ink.allCases.map { ink in
                let color: Color = switch ink {
                case .line: muted.mix(with: border, by: 0.2)
                case .lifeline: border.mix(with: muted, by: 0.25)
                case .nodeFill: dark ? hover : surface
                case .nodeStroke: border.mix(with: muted, by: 0.35)
                case .noteFill: raised.mix(with: accent, by: 0.08)
                case .noteStroke: border.mix(with: accent, by: 0.35)
                case .blockStroke: border.mix(with: muted, by: 0.15)
                case .tagFill: raised.mix(with: accent, by: 0.14)
                case .text: text
                case .secondary: muted
                case .card: card
                }
                return (ink, color)
            })
        }
    }

    static func sources() throws -> [(String, String)] {
        try StateGraphicTests.names.map { ($0, try StateDiagramTests.fixture($0)) }
            + [("state-at-the-limits", StateGraphicTests.atTheLimits),
               ("state-stacked-loops", StateGraphicTests.stackedLoops),
               ("state-loops-and-notes", StateGraphicTests.loopsAndNotes),
               ("state-loop-between-notes", StateGraphicTests.loopBetweenNotes),
               ("state-loops-sharing-note-side", StateGraphicTests.loopsSharingNoteSide)]
            + FlowchartDiagramTests.drawn.map { ($0, try FlowchartDiagramTests.fixture($0)) }
            + [("flowchart-every-shape", FlowchartGraphicTests.everyShape)]
            + SequenceGraphicTests.names.map { ($0, try FlowchartDiagramTests.fixture($0)) }
            + [("sequence-everything", SequenceGraphicTests.everything)]
            + ClassGraphicTests.drawn.map { ($0, try FlowchartDiagramTests.fixture($0)) }
            + ["er-orders", "er-sideways", "mindmap-release", "pie-allocation", "gantt-release", "timeline-rollout"].map { ($0, try FlowchartDiagramTests.fixture($0)) }
    }

    @Test func drawsEachFixture() throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["KIT_MERMAID_SNAPSHOTS"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = MermaidGraphicCache()
        let fixture = ProcessInfo.processInfo.environment["KIT_MERMAID_SNAPSHOT_FIXTURE"]
        let sources = try Self.sources().filter { fixture == nil || $0.0 == fixture }
        try #require(!sources.isEmpty)
        for (name, source) in sources {
            let diagram = try GraphDiagram.read(source).get()
            for width in Self.widths {
                // A debug build can take longer than the app's budget on the
                // largest diagram; that one is laid out as its source asks,
                // without the budget, and its file says so.
                var unbudgeted = false
                let graphic: MermaidGraphic
                switch cache.graphic(diagram, source: source, fonts: Self.fonts, fitting: width.map { $0 - Self.inset * 2 }) {
                case .success(let fitted): graphic = fitted
                case .failure(let notDrawn):
                    #expect(notDrawn == LayoutBudget.overrun)
                    unbudgeted = true
                    graphic = try MermaidGraphic.make(diagram, fonts: Self.fonts,
                                                      direction: LayeredGraphic.Direction(diagram.direction),
                                                      budget: LayoutBudget(.seconds(5)))
                }
                for palette in [Palette.light, Palette.dark] {
                    let picture = MermaidGraphicPicture(graphic: graphic, fonts: Self.fonts, colors: palette.inks,
                                                        dark: palette.dark)
                        .padding(Self.inset)
                        .frame(minWidth: width, alignment: .leading)
                        .background(palette.card)
                    let renderer = ImageRenderer(content: picture)
                    renderer.scale = 2
                    let image = try #require(renderer.cgImage)
                    let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    let suffix = (width.map { "mac-card-\(Int($0))pt" } ?? "natural") + (unbudgeted ? "-unbudgeted" : "")
                    let file = directory.appendingPathComponent("\(name)-\(suffix)-\(palette.dark ? "dark" : "light").png")
                    try png.write(to: file)
                    #expect(FileManager.default.fileExists(atPath: file.path))
                }
            }
        }
    }

    /// The group test graphs, at their own size, flowing down and right.
    @Test func drawsEachGroupGraph() throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["KIT_MERMAID_SNAPSHOTS"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let graphs = [("crossing", GroupGraphicTests.crossing), ("own-direction", GroupGraphicTests.ownDirection),
                      ("loops", GroupGraphicTests.loops), ("mixed", GroupGraphicTests.mixed)]
        for (name, graph) in graphs {
            for direction in [LayeredGraphic.Direction.down, .right] {
                let graphic = try LayeredGraphic.make(graph, fonts: Self.fonts, direction: direction,
                                                      budget: LayoutBudget(.seconds(5)))
                for palette in [Palette.light, Palette.dark] {
                    let picture = MermaidGraphicPicture(graphic: graphic, fonts: Self.fonts, colors: palette.inks,
                                                        dark: palette.dark)
                        .padding(Self.inset)
                        .background(palette.card)
                    let renderer = ImageRenderer(content: picture)
                    renderer.scale = 2
                    let image = try #require(renderer.cgImage)
                    let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    let file = directory.appendingPathComponent(
                        "group-\(name)-\(direction)-\(palette.dark ? "dark" : "light").png")
                    try png.write(to: file)
                    #expect(FileManager.default.fileExists(atPath: file.path))
                }
            }
        }
    }
}
#endif
