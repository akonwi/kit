import CoreGraphics
import CoreText
import Foundation
import KitMermaid

/// A sequence diagram laid out as a graphic (ADR 0092), as Mermaid draws
/// one in Kit's look: a column for each participant, its box (or an actor's
/// figure) above and below its lifeline, each message a straight line
/// between lifelines with its text above, a message to itself a loop beside
/// its lifeline with its text past the loop, notes beside or over
/// lifelines, blocks framed with their keyword in a tag at the corner and
/// their condition beside it, dividers dashed across their block, `rect`
/// blocks as tinted bands, activations as narrow bars on the lifelines,
/// each nested one stepped right, with messages stopping at their edge, and
/// `autonumber`'s numbers on badges where the messages leave. Text is
/// wrapped rather than cut.
enum SequenceGraphic {
    /// The radius of a participant box's corners.
    static let boxRadius: CGFloat = 6
    /// Space around a participant's name in its box, and in a compact
    /// graphic, and a box's narrowest width.
    static let boxPadding = CGSize(width: 16, height: 9)
    static let compactBoxPadding = CGSize(width: 10, height: 8)
    static let boxMinimumWidth: CGFloat = 64
    /// The least space between participants' boxes, and in a compact
    /// graphic.
    static let participantGap: CGFloat = 24
    static let compactParticipantGap: CGFloat = 14
    /// An actor's figure, and the space between it and the name under it.
    static let figureSize = CGSize(width: 24, height: 34)
    static let figureGap: CGFloat = 3
    /// The widest a message's, a note's or a condition's text runs before
    /// it wraps, and in a compact graphic.
    static let textLimit: CGFloat = 200
    static let compactTextLimit: CGFloat = 150
    /// The least space between a message's text and the lifelines it runs
    /// between.
    static let messagePadding: CGFloat = 14
    /// Space between a message's text and its line.
    static let textGap: CGFloat = 3
    /// Space between one statement and the next down the lifelines, and in
    /// a compact graphic.
    static let rowGap: CGFloat = 18
    static let compactRowGap: CGFloat = 14
    /// A loop's reach past its lifeline, its least height, the radius of
    /// its corners, and the space between it and its text.
    static let loopWidth: CGFloat = 28
    static let loopHeight: CGFloat = 20
    static let loopRadius: CGFloat = 6
    static let loopTextGap: CGFloat = 8
    /// The radius of a number's badge, which is as wide as its number
    /// needs, and the space beside its number.
    static let badgeRadius: CGFloat = 8.5
    static let badgePadding: CGFloat = 4
    /// Space around a note's text, between a note beside a lifeline and the
    /// lifeline, and how far a note over lifelines reaches past them.
    static let notePadding = LayeredGraphic.notePadding
    static let noteGap: CGFloat = 10
    static let noteOverhang: CGFloat = 14
    /// Space between a block's frame and what it holds, inside its foot.
    static let framePadding: CGFloat = 12
    static let frameFoot: CGFloat = 10
    /// Space around a keyword in its tag, between the tag and the
    /// condition, and between a block's heading or divider and what
    /// follows it.
    static let tagPadding = CGSize(width: 7, height: 3)
    static let tagRadius: CGFloat = 4
    static let conditionGap: CGFloat = 8
    static let sectionGap: CGFloat = 12
    /// Space between a band and what it holds.
    static let bandPadding: CGFloat = 8
    /// The least distance between a frame's or a band's side and a
    /// lifeline it doesn't run along.
    static let sideClearance: CGFloat = 6
    /// An activation's width; each one nested in another is stepped right
    /// by half of it.
    static let activationWidth: CGFloat = 10

    /// A block or a `rect` band still open, and what it holds so far.
    private struct Open {
        var top: CGFloat
        /// The block's start, or nil for a band.
        var section: SequenceDiagram.Section?
        var hue: MermaidGraphic.Hue?
        /// How far left and right what it holds reaches, once it holds
        /// something.
        var reach: ClosedRange<CGFloat>?
        /// Its dividers: where each is, and its condition's lines.
        var dividers: [(y: CGFloat, lines: [GraphicText.Line])] = []
        /// Its heading: its tag's size, and its condition's lines.
        var tag = CGSize.zero
        var condition: [GraphicText.Line] = []
        /// The least width its heading and dividers' conditions need.
        var least: CGFloat = 0
    }

    static func make(_ diagram: SequenceDiagram, fonts: MermaidGraphic.Fonts, compact: Bool,
                     budget: LayoutBudget) throws -> MermaidGraphic {
        try budget.check()
        let participants = diagram.participants
        let count = participants.count
        guard count > 0 else { throw NotDrawn(reason: "the diagram has no participants") }
        let padding = compact ? compactBoxPadding : boxPadding
        let gap = compact ? compactParticipantGap : participantGap
        let limit = compact ? compactTextLimit : textLimit
        let nameLimit = compact ? LayeredGraphic.compactTextLimit : LayeredGraphic.nodeTextLimit
        let rowGap = compact ? compactRowGap : rowGap
        let nameLine = GraphicText.lineHeight(fonts.node)
        let textLine = GraphicText.lineHeight(fonts.label)
        let keywordFont = fonts.font(.keyword)
        let numberFont = fonts.font(.number)
        func wrap(_ lines: [String]) -> [GraphicText.Line] { GraphicText.wrap(lines, fonts.label, limit: limit) }
        func widest(_ lines: [GraphicText.Line]) -> CGFloat { lines.map(\.width).max() ?? 0 }

        // Each participant's name and the size of its box or figure with
        // its name.
        let names = participants.map {
            GraphicText.wrap($0.lines.isEmpty ? [$0.id] : $0.lines, fonts.node, limit: nameLimit)
        }
        let shapes: [CGSize] = participants.indices.map { index in
            let wide = widest(names[index]), tall = CGFloat(max(names[index].count, 1)) * nameLine
            if participants[index].actor {
                return CGSize(width: max(figureSize.width, wide), height: figureSize.height + figureGap + tall)
            }
            return CGSize(width: max(boxMinimumWidth, wide + padding.width * 2), height: tall + padding.height * 2)
        }
        let head = shapes.map(\.height).max() ?? 0

        // Each statement's text, wrapped, and the badges' widths.
        var texts: [[GraphicText.Line]] = []
        var badges: [CGFloat] = []
        for step in diagram.steps {
            var badge: CGFloat = 0
            switch step {
            case .message(let message):
                texts.append(wrap(message.lines))
                if let number = message.number {
                    badge = max(badgeRadius * 2, GraphicText.width(number, numberFont) + badgePadding * 2)
                }
            case .note(let note): texts.append(wrap(note.lines))
            case .open(let section), .divider(let section): texts.append(wrap(bracketed(section.lines)))
            case .close, .band, .bandEnd, .activate, .deactivate: texts.append([])
            }
            badges.append(badge)
        }

        // How far right of its lifeline each participant's activations
        // reach at most, nested ones stepped right.
        var deepest = Array(repeating: 0, count: count), depth = Array(repeating: 0, count: count)
        for step in diagram.steps {
            if case .activate(let index) = step {
                depth[index] += 1
                deepest[index] = max(deepest[index], depth[index])
            } else if case .deactivate(let index) = step {
                depth[index] -= 1
            }
        }
        let barReach = deepest.map { CGFloat($0) * activationWidth / 2 }

        // Column centers: each far enough from those to its left for the
        // boxes, activations, messages and notes between them.
        var needs: [(from: Int, to: Int, apart: CGFloat)] = []
        for index in 0..<count - 1 {
            needs.append((index, index + 1, shapes[index].width / 2 + shapes[index + 1].width / 2 + gap))
            if deepest[index] > 0 {
                needs.append((index, index + 1, barReach[index] + activationWidth / 2 + gap))
            }
        }
        for (at, step) in diagram.steps.enumerated() {
            let wide = widest(texts[at])
            switch step {
            case .message(let message):
                let clear = max(messagePadding, badges[at] / 2 + badgePadding)
                if message.from != message.to {
                    // Text centered between the lifelines stays clear of the
                    // activations on the left one.
                    let left = min(message.from, message.to)
                    needs.append((left, max(message.from, message.to), wide + clear * 2 + barReach[left] * 2))
                } else if message.from + 1 < count {
                    needs.append((message.from, message.from + 1,
                                  loopWidth + max(0, barReach[message.from] - activationWidth / 2)
                                      + (wide > 0 ? loopTextGap + wide : 0) + messagePadding))
                }
            case .note(let note):
                let width = wide + notePadding.width * 2
                switch note.placement {
                case .right:
                    if note.to + 1 < count { needs.append((note.to, note.to + 1, width + noteGap * 2)) }
                case .left:
                    if note.from > 0 { needs.append((note.from - 1, note.from, width + noteGap * 2)) }
                case .over where note.from == note.to:
                    if note.from > 0 { needs.append((note.from - 1, note.from, width / 2 + noteGap)) }
                    if note.from + 1 < count { needs.append((note.from, note.from + 1, width / 2 + noteGap)) }
                case .over:
                    needs.append((note.from, note.to, width - noteOverhang * 2))
                }
            default: break
            }
        }
        var centers: [CGFloat] = []
        for index in 0..<count {
            var center = shapes[index].width / 2
            for need in needs where need.to == index { center = max(center, centers[need.from] + need.apart) }
            centers.append(center)
        }

        var bands: [MermaidGraphic.Element] = []
        var frames: [MermaidGraphic.Element] = []
        var lines: [MermaidGraphic.Element] = []
        var boxes: [MermaidGraphic.Element] = []
        var words: [MermaidGraphic.Element] = []
        var hits: [MermaidGraphic.Hit] = []
        /// Where text crosses lifelines, which leave a gap for it.
        var gaps: [CGRect] = []
        var inked = CGRect.null
        /// Lines of text: centered on x, or from it when leading, from top.
        func write(_ lines: [GraphicText.Line], x: CGFloat, top: CGFloat, height: CGFloat, leading: Bool = false,
                   _ role: MermaidGraphic.TextRole) -> CGRect {
            for (row, line) in lines.enumerated() {
                words.append(.text(line.text, at: CGPoint(x: leading ? x + line.width / 2 : x,
                                                          y: top + height * (CGFloat(row) + 0.5)), role))
            }
            let wide = widest(lines)
            let rect = CGRect(x: leading ? x : x - wide / 2, y: top, width: wide, height: CGFloat(lines.count) * height)
            if !lines.isEmpty { inked = inked.union(rect) }
            return rect
        }
        func add(_ element: MermaidGraphic.Element, to list: inout [MermaidGraphic.Element]) {
            list.append(element)
            inked = inked.union(element.extent)
        }

        /// A message's number on its badge.
        func addBadge(_ rect: CGRect, _ number: String, _ part: Part) {
            add(.badge(rect), to: &boxes)
            words.append(.text(number, at: CGPoint(x: rect.midX, y: rect.midY), .number))
            hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
        }

        /// Each participant's open activations' tops, innermost last, and
        /// the activations drawn, with how many each is inside.
        var activations: [[CGFloat]] = Array(repeating: [], count: count)
        var bars: [(rect: CGRect, depth: Int)] = []
        /// Where an activation starting or ending at the last message's
        /// arrow does, while only activations have followed it.
        var arrow: (start: CGFloat, end: CGFloat)?
        /// How far left and right a participant's open activations reach,
        /// with `more` still to open, or its lifeline when it has none.
        func reach(_ index: Int, more: Int = 0) -> ClosedRange<CGFloat> {
            let open = activations[index].count + more
            guard open > 0 else { return centers[index]...centers[index] }
            return centers[index] - activationWidth / 2...centers[index] + CGFloat(open) * activationWidth / 2
        }

        var stack: [Open] = []
        /// How many bands each open band is inside.
        var bandDepths: [Int] = []
        func widen(_ reach: ClosedRange<CGFloat>) {
            guard !stack.isEmpty else { return }
            let found = stack[stack.count - 1].reach
            stack[stack.count - 1].reach = found.map { min($0.lowerBound, reach.lowerBound)...max($0.upperBound, reach.upperBound) }
                ?? reach
        }
        /// A frame's or band's sides, around what it holds, kept off the
        /// lifelines.
        func sides(_ open: Open, padding: CGFloat) -> (CGFloat, CGFloat) {
            let reach = open.reach ?? centers[0]...centers[count - 1]
            var x0 = reach.lowerBound - padding
            var x1 = max(reach.upperBound + padding, x0 + open.least)
            for center in centers {
                if abs(center - x0) < sideClearance { x0 = center - sideClearance }
                if abs(center - x1) < sideClearance { x1 = center + sideClearance }
            }
            return (x0, x1)
        }

        var y = head + rowGap
        for (at, step) in diagram.steps.enumerated() {
            let text = texts[at]
            let wide = widest(text), tall = CGFloat(text.count) * textLine
            switch step {
            case .activate, .deactivate: break
            default: arrow = nil
            }
            switch step {
            case .message(let message):
                let part = Part(.message, message.event)
                let a = centers[message.from], b = centers[message.to]
                // The activations this message starts on its receiver, which
                // it stops at as it does at those already open.
                var opening = 0
                for next in diagram.steps[(at + 1)...] {
                    if case .activate(let index) = next {
                        if index == message.to { opening += 1 }
                    } else if case .deactivate = next {
                        continue
                    } else {
                        break
                    }
                }
                let sender = reach(message.from), receiver = reach(message.to, more: opening)
                let badge = badges[at]
                let ending = Self.ending(message.end), beginning = Self.ending(message.start)
                let stroke: MermaidGraphic.Stroke = message.dashed ? .dotted : .solid
                if message.from != message.to {
                    let line = y + (tall > 0 ? tall + textGap : 0) + (badge > 0 && tall == 0 ? badgeRadius : 0)
                    if tall > 0 {
                        let rect = write(text, x: (a + b) / 2, top: y, height: textLine, .message)
                        gaps.append(rect)
                        hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
                    }
                    let way: CGFloat = b > a ? 1 : -1
                    let start = CGPoint(x: way > 0 ? max(a + badge / 2, sender.upperBound) : min(a - badge / 2, sender.lowerBound),
                                        y: line)
                    let end = CGPoint(x: way > 0 ? receiver.lowerBound : receiver.upperBound, y: line)
                    add(.edge(MermaidGraphic.Edge(from: start, to: end, part: part, stroke: stroke, ending: ending,
                                                  beginning: beginning)), to: &lines)
                    hits.append(MermaidGraphic.Hit(part: part, shape: .line([start, end])))
                    if badge > 0 {
                        let rect = CGRect(x: a - badge / 2, y: line - badgeRadius, width: badge, height: badgeRadius * 2)
                        addBadge(rect, message.number ?? "", part)
                    }
                    widen(min(a, b) - badge / 2...max(a, b) + badge / 2)
                    widen(sender)
                    widen(receiver)
                    arrow = (line, line)
                    y = line + max(badge > 0 ? badgeRadius : 0, MermaidGraphic.headWidth / 2) + rowGap
                } else {
                    // A loop out to the right and back, its text past it.
                    let top = y + (badge > 0 ? badgeRadius : 0)
                    let height = max(loopHeight, tall)
                    // Past any activations it leaves from or returns to.
                    let barred = max(sender.upperBound, receiver.upperBound) - a
                    let start = CGPoint(x: max(a + badge / 2, sender.upperBound), y: top)
                    let side = a + loopWidth + max(0, barred - activationWidth / 2)
                    let back = receiver.upperBound
                    let bottom = top + height
                    let r = loopRadius
                    let curves = [
                        MermaidGraphic.Curve.straight(from: start, to: CGPoint(x: side - r, y: top)),
                        MermaidGraphic.Curve(control1: CGPoint(x: side - r / 2, y: top), control2: CGPoint(x: side, y: top + r / 2),
                                             end: CGPoint(x: side, y: top + r)),
                        MermaidGraphic.Curve.straight(from: CGPoint(x: side, y: top + r), to: CGPoint(x: side, y: bottom - r)),
                        MermaidGraphic.Curve(control1: CGPoint(x: side, y: bottom - r / 2),
                                             control2: CGPoint(x: side - r / 2, y: bottom), end: CGPoint(x: side - r, y: bottom)),
                        MermaidGraphic.Curve.straight(from: CGPoint(x: side - r, y: bottom), to: CGPoint(x: back, y: bottom)),
                    ]
                    let edge = MermaidGraphic.Edge(start: start, curves: curves, part: part, stroke: stroke, ending: ending,
                                                   beginning: beginning)
                    add(.edge(edge), to: &lines)
                    hits.append(MermaidGraphic.Hit(part: part, shape: .line(edge.points())))
                    var right = side
                    if tall > 0 {
                        let rect = write(text, x: side + loopTextGap, top: top + height / 2 - tall / 2, height: textLine,
                                         leading: true, .message)
                        gaps.append(rect)
                        hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
                        right = rect.maxX
                    }
                    if badge > 0 {
                        let rect = CGRect(x: a - badge / 2, y: top - badgeRadius, width: badge, height: badgeRadius * 2)
                        addBadge(rect, message.number ?? "", part)
                    }
                    widen(min(sender.lowerBound, a - max(badge / 2, MermaidGraphic.headWidth))...right)
                    // An activation the loop starts starts where it returns.
                    arrow = (bottom, top)
                    y = bottom + rowGap
                }
            case .note(let note):
                let part = Part(.note, note.event)
                var width = wide + notePadding.width * 2
                let height = max(tall, textLine) + notePadding.height * 2
                let x0: CGFloat
                var reach: ClosedRange<CGFloat>
                switch note.placement {
                case .right:
                    x0 = centers[note.to] + noteGap
                    reach = centers[note.to]...x0 + width
                case .left:
                    x0 = centers[note.from] - noteGap - width
                    reach = x0...centers[note.from]
                case .over where note.from == note.to:
                    x0 = centers[note.from] - width / 2
                    reach = x0...x0 + width
                case .over:
                    x0 = centers[note.from] - noteOverhang
                    width = max(width, centers[note.to] - centers[note.from] + noteOverhang * 2)
                    reach = x0...x0 + width
                }
                let rect = CGRect(x: x0, y: y, width: width, height: height)
                add(.note(rect), to: &boxes)
                _ = write(text, x: rect.midX, top: rect.midY - tall / 2, height: textLine, .note)
                hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
                reach = min(reach.lowerBound, rect.minX)...max(reach.upperBound, rect.maxX)
                widen(reach)
                y = rect.maxY + rowGap
            case .open(let section):
                let keyword = GraphicText.width(section.keyword, keywordFont)
                let tag = CGSize(width: keyword + tagPadding.width * 2,
                                 height: GraphicText.lineHeight(keywordFont) + tagPadding.height * 2)
                var open = Open(top: y, section: section, tag: tag, condition: text)
                open.least = tag.width + (wide > 0 ? conditionGap + wide : 0) + framePadding
                stack.append(open)
                y += max(tag.height, tall) + sectionGap
            case .divider:
                guard !stack.isEmpty else { continue }
                let line = y - rowGap / 2
                stack[stack.count - 1].dividers.append((line, text))
                stack[stack.count - 1].least = max(stack[stack.count - 1].least, wide + framePadding * 2)
                y = tall > 0 ? line + textGap + tall + sectionGap : line + rowGap / 2 + sectionGap / 2
            case .close:
                guard let open = stack.popLast(), let section = open.section else { continue }
                let part = Part(.block, section.event)
                let (x0, x1) = sides(open, padding: framePadding)
                let bottom = y - rowGap + frameFoot
                let frame = CGRect(x: x0, y: open.top, width: x1 - x0, height: bottom - open.top)
                add(.frame(frame), to: &frames)
                hits.append(MermaidGraphic.Hit(part: part, shape: .line([
                    CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY),
                    CGPoint(x: frame.maxX, y: frame.maxY), CGPoint(x: frame.minX, y: frame.maxY),
                    CGPoint(x: frame.minX, y: frame.minY),
                ])))
                let tag = CGRect(origin: CGPoint(x: x0, y: open.top), size: open.tag)
                add(.tag(tag), to: &boxes)
                words.append(.text(section.keyword, at: CGPoint(x: tag.midX, y: tag.midY), .keyword))
                hits.append(MermaidGraphic.Hit(part: part, shape: .box(tag)))
                if !open.condition.isEmpty {
                    let tall = CGFloat(open.condition.count) * textLine
                    let rect = write(open.condition, x: tag.maxX + conditionGap,
                                     top: open.top + max(0, (tag.height - tall) / 2), height: textLine, leading: true,
                                     .condition)
                    gaps.append(rect)
                    hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
                }
                for divider in open.dividers {
                    let from = CGPoint(x: x0, y: divider.y), to = CGPoint(x: x1, y: divider.y)
                    add(.divider(from, to), to: &frames)
                    hits.append(MermaidGraphic.Hit(part: part, shape: .line([from, to])))
                    if !divider.lines.isEmpty {
                        let rect = write(divider.lines, x: x0 + framePadding, top: divider.y + textGap, height: textLine,
                                         leading: true, .condition)
                        gaps.append(rect)
                        hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
                    }
                }
                widen(x0...x1)
                y = bottom + rowGap
            case .band(let color):
                stack.append(Open(top: y, hue: color.flatMap(Self.hue)))
                bandDepths.append(stack.count(where: { $0.section == nil }) - 1)
                y += bandPadding
            case .activate(let index):
                activations[index].append(arrow?.start ?? y - rowGap / 2)
                widen(reach(index))
            case .deactivate(let index):
                guard let top = activations[index].popLast() else { continue }
                let depth = activations[index].count
                let x = centers[index] - activationWidth / 2 + CGFloat(depth) * activationWidth / 2
                let bottom = arrow?.end ?? y - rowGap / 2
                bars.append((CGRect(x: x, y: top, width: activationWidth, height: max(0, bottom - top)), depth))
            case .bandEnd:
                guard let open = stack.popLast() else { continue }
                let (x0, x1) = sides(open, padding: bandPadding)
                // An empty band is still as tall as its padding.
                let bottom = max(y - rowGap + bandPadding, open.top + bandPadding * 2)
                add(.band(CGRect(x: x0, y: open.top, width: x1 - x0, height: bottom - open.top), open.hue,
                          depth: bandDepths.popLast() ?? 0), to: &bands)
                widen(x0...x1)
                y = bottom + rowGap
            }
            try budget.check()
        }

        // Participants above and below their lifelines, which run between
        // them, leaving gaps for the text that crosses them.
        let foot = y
        // Activations still open run to the participants below.
        for index in 0..<count {
            while let top = activations[index].popLast() {
                let depth = activations[index].count
                let x = centers[index] - activationWidth / 2 + CGFloat(depth) * activationWidth / 2
                bars.append((CGRect(x: x, y: top, width: activationWidth, height: max(0, foot - top)), depth))
            }
        }
        // Each activation is drawn over those it's inside.
        var drawnBars: [MermaidGraphic.Element] = []
        for bar in bars.enumerated().sorted(by: { ($0.element.depth, $0.offset) < ($1.element.depth, $1.offset) }) {
            add(.activation(bar.element.rect), to: &drawnBars)
        }
        var shapesDrawn: [MermaidGraphic.Element] = []
        var lifelines: [MermaidGraphic.Element] = []
        for (index, participant) in participants.enumerated() {
            let part = Part(.participant, index)
            let center = centers[index], size = shapes[index]
            for top in [head - size.height, foot] {
                let rect = CGRect(x: center - size.width / 2, y: top, width: size.width, height: size.height)
                if participant.actor {
                    let figure = CGRect(x: center - figureSize.width / 2, y: top, width: figureSize.width,
                                        height: figureSize.height)
                    add(.node(.actor, figure), to: &shapesDrawn)
                    _ = write(names[index], x: center, top: figure.maxY + figureGap, height: nameLine, .node)
                } else {
                    add(.node(.box(radius: boxRadius), rect), to: &shapesDrawn)
                    _ = write(names[index], x: center, top: rect.midY - CGFloat(names[index].count) * nameLine / 2,
                              height: nameLine, .node)
                }
                hits.append(MermaidGraphic.Hit(part: part, shape: .box(rect)))
            }
            let top = CGPoint(x: center, y: head), bottom = CGPoint(x: center, y: foot)
            hits.append(MermaidGraphic.Hit(part: part, shape: .line([top, bottom])))
            var from = head
            for gap in gaps.filter({ $0.minX - 2 <= center && center <= $0.maxX + 2 }).sorted(by: { $0.minY < $1.minY }) {
                let stop = gap.minY - 2
                if stop > from { add(.lifeline(CGPoint(x: center, y: from), CGPoint(x: center, y: stop)), to: &lifelines) }
                from = max(from, gap.maxY + 2)
            }
            if foot > from { add(.lifeline(CGPoint(x: center, y: from), CGPoint(x: center, y: foot)), to: &lifelines) }
        }

        // The title above it all, then a margin around everything drawn.
        let margin = LayeredGraphic.margin
        let titleLine = GraphicText.lineHeight(fonts.title)
        let titleLines = diagram.title.isEmpty ? [] :
            GraphicText.wrap([diagram.title], fonts.title, limit: max(240, inked.width))
        let titleHeight = titleLines.isEmpty ? 0 : CGFloat(titleLines.count) * titleLine + LayeredGraphic.titleGap
        let width = max(inked.width, widest(titleLines)) + margin * 2
        let height = inked.height + titleHeight + margin * 2
        if width > LayeredGraphic.maxSide || height > LayeredGraphic.maxSide || width * height > LayeredGraphic.maxArea {
            throw NotDrawn(reason: "the diagram is too large to draw")
        }
        let shift = CGVector(dx: margin + (width - margin * 2 - inked.width) / 2 - inked.minX,
                             dy: margin + titleHeight - inked.minY)
        var titles: [MermaidGraphic.Element] = []
        for (row, line) in titleLines.enumerated() {
            titles.append(.text(line.text, at: CGPoint(x: width / 2, y: margin + titleLine * (CGFloat(row) + 0.5)), .title))
        }
        // Bands close innermost first; each is drawn over the bands it's in.
        let layered = bands.enumerated().sorted { lhs, rhs in
            func depth(_ element: MermaidGraphic.Element) -> Int {
                if case .band(_, _, let depth) = element { return depth }
                return 0
            }
            return (depth(lhs.element), lhs.offset) < (depth(rhs.element), rhs.offset)
        }.map(\.element)
        let elements = (layered + lifelines + frames + drawnBars + lines + boxes + shapesDrawn + words)
            .map { $0.moved(by: shift) }
        return MermaidGraphic(size: CGSize(width: width.rounded(.up), height: height.rounded(.up)),
                              elements: elements + titles, hits: hits.map { $0.moved(by: shift) },
                              summary: summary(diagram))
    }

    /// A condition's lines in brackets, as Mermaid shows it.
    static func bracketed(_ lines: [String]) -> [String] {
        guard var result = lines.isEmpty ? nil : lines else { return [] }
        result[0] = "[" + result[0]
        result[result.count - 1] += "]"
        return result
    }

    /// What a message's head is drawn as.
    static func ending(_ head: SequenceDiagram.Head) -> MermaidGraphic.Ending {
        switch head {
        case .none: .none
        case .filled: .arrow
        case .open: .open
        case .cross: .cross
        }
    }

    /// The theme hue nearest a color's, or nil for a color too gray to
    /// have one, which is tinted with the theme's neutral color.
    static func hue(_ color: SequenceDiagram.Color) -> MermaidGraphic.Hue? {
        let (_, chroma, angle) = OKLCH.from(red: color.red, green: color.green, blue: color.blue)
        guard chroma >= 0.03 else { return nil }
        func distance(_ hue: MermaidGraphic.Hue) -> Double {
            let apart = abs(hue.angle - angle).truncatingRemainder(dividingBy: 360)
            return min(apart, 360 - apart)
        }
        return MermaidGraphic.Hue.allCases.min { distance($0) < distance($1) }
    }

    /// What the diagram is, for VoiceOver.
    static func summary(_ diagram: SequenceDiagram) -> String {
        var messages = 0, notes = 0, blocks = 0
        for step in diagram.steps {
            switch step {
            case .message: messages += 1
            case .note: notes += 1
            case .open: blocks += 1
            default: break
            }
        }
        func counted(_ count: Int, _ thing: String) -> String { "\(count) \(thing)\(count == 1 ? "" : "s")" }
        var summary = "Sequence diagram"
        if !diagram.title.isEmpty { summary += ", \(diagram.title)" }
        summary += ", \(counted(diagram.participants.count, "participant")), \(counted(messages, "message"))"
        if notes > 0 { summary += ", \(counted(notes, "note"))" }
        if blocks > 0 { summary += ", \(counted(blocks, "block"))" }
        return summary
    }
}

/// Colors in OKLCH: lightness from 0 to 1, chroma, and hue in degrees.
enum OKLCH {
    static func from(red: Double, green: Double, blue: Double) -> (lightness: Double, chroma: Double, hue: Double) {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let r = linear(red), g = linear(green), b = linear(blue)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        let lightness = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let bb = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        var hue = atan2(bb, a) * 180 / .pi
        if hue < 0 { hue += 360 }
        return (lightness, (a * a + bb * bb).squareRoot(), hue)
    }

    /// A color in sRGB from 0 to 1, clamped where it falls outside.
    static func rgb(lightness: Double, chroma: Double, hue: Double) -> (red: Double, green: Double, blue: Double) {
        let angle = hue * .pi / 180
        let a = chroma * cos(angle), b = chroma * sin(angle)
        let l = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3)
        func gamma(_ value: Double) -> Double {
            let clamped = max(0, min(1, value))
            return clamped <= 0.0031308 ? clamped * 12.92 : 1.055 * pow(clamped, 1 / 2.4) - 0.055
        }
        return (gamma(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
                gamma(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
                gamma(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s))
    }
}
