import Foundation

/// A sequence diagram as the Apple clients draw it as a graphic (ADR 0092):
/// the subset `apps/cli/tui/mermaid/sequence.ard` reads, with its text
/// uncut and broken at `<br/>`, and its `rect` blocks, which the terminal
/// doesn't draw. Its parts are numbered as the terminal's: a participant by
/// the order the source first names it, and a message, a note or a block by
/// its statement among the messages, notes, block starts, dividers and
/// block ends.
public struct SequenceDiagram: Equatable, Sendable {
    public struct Participant: Equatable, Sendable {
        public let id: String
        /// Its label, a line each.
        public let lines: [String]
        /// Whether it is an `actor`, drawn as a figure rather than a box.
        public let actor: Bool
    }

    /// What a message's line ends in.
    public enum Head: Equatable, Sendable {
        case none, filled, open, cross

        init(_ head: Sequence.Head) {
            switch head {
            case .none: self = .none
            case .filled: self = .filled
            case .open: self = .open
            case .cross: self = .cross
            }
        }
    }

    public struct Message: Equatable, Sendable {
        /// Its part's index.
        public let event: Int
        public let from: Int
        public let to: Int
        public let dashed: Bool
        /// The head at its sender's end, which a message both ways has, and
        /// at its receiver's.
        public let start: Head
        public let end: Head
        /// Its text, a line each, or none.
        public let lines: [String]
        /// The number `autonumber` gives it.
        public let number: String?
    }

    public enum Placement: Equatable, Sendable { case left, right, over }

    public struct Note: Equatable, Sendable {
        /// Its part's index.
        public let event: Int
        public let placement: Placement
        /// The participants it is beside or over, the leftmost first; the
        /// same one when it is on one.
        public let from: Int
        public let to: Int
        public let lines: [String]
    }

    /// A block's start, or a divider in it, with its condition.
    public struct Section: Equatable, Sendable {
        /// Its statement's index; a block's start's is the block's part's.
        public let event: Int
        /// `loop`, `alt`, `opt`, `par`, `critical` or `break`; or `else`,
        /// `and` or `option`.
        public let keyword: String
        /// Its condition, a line each, or none.
        public let lines: [String]
    }

    /// A color a `rect` block is given, in sRGB from 0 to 1.
    public struct Color: Equatable, Sendable {
        public let red: Double
        public let green: Double
        public let blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        /// A CSS color as Mermaid takes it after `rect`: `rgb(…)`,
        /// `rgba(…)`, a hex color or a color name; nil for anything else.
        /// Transparency is ignored.
        public init?(_ written: String) {
            let value = Go.toLower(Go.trimSpace(written))
            if value.hasPrefix("rgb") {
                guard let open = value.firstIndex(of: "("), value.hasSuffix(")"),
                      ["rgb", "rgba"].contains(Go.trimSpace(String(value[..<open]))) else { return nil }
                let inside = value[value.index(after: open)..<value.index(before: value.endIndex)]
                let channels = inside.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" }).map(String.init)
                guard channels.count == 3 || channels.count == 4 else { return nil }
                var rgb: [Double] = []
                // Every channel must be a number; transparency is read
                // only to check it.
                for (index, channel) in channels.enumerated() {
                    let percent = channel.hasSuffix("%")
                    guard let number = Double(percent ? String(channel.dropLast()) : channel) else { return nil }
                    if index < 3 { rgb.append(max(0, min(1, percent ? number / 100 : number / 255))) }
                }
                self.init(red: rgb[0], green: rgb[1], blue: rgb[2])
                return
            }
            var number: UInt32
            if value.hasPrefix("#") {
                var hex = String(value.dropFirst())
                // Every digit must be hex, the alpha's too, though only the color is kept.
                guard hex.allSatisfy(\.isHexDigit) else { return nil }
                if hex.count == 3 || hex.count == 4 { hex = String(hex.prefix(3).flatMap { [$0, $0] }) }
                guard hex.count == 6 || hex.count == 8, let found = UInt32(hex.prefix(6), radix: 16) else { return nil }
                number = found
            } else {
                guard let named = Self.names[value] else { return nil }
                number = named
            }
            self.init(red: Double(number >> 16 & 0xFF) / 255, green: Double(number >> 8 & 0xFF) / 255,
                      blue: Double(number & 0xFF) / 255)
        }

        /// CSS's color names.
        static let names: [String: UInt32] = [
            "aliceblue": 0xF0F8FF, "antiquewhite": 0xFAEBD7, "aqua": 0x00FFFF, "aquamarine": 0x7FFFD4,
            "azure": 0xF0FFFF, "beige": 0xF5F5DC, "bisque": 0xFFE4C4, "black": 0x000000, "blanchedalmond": 0xFFEBCD,
            "blue": 0x0000FF, "blueviolet": 0x8A2BE2, "brown": 0xA52A2A, "burlywood": 0xDEB887,
            "cadetblue": 0x5F9EA0, "chartreuse": 0x7FFF00, "chocolate": 0xD2691E, "coral": 0xFF7F50,
            "cornflowerblue": 0x6495ED, "cornsilk": 0xFFF8DC, "crimson": 0xDC143C, "cyan": 0x00FFFF,
            "darkblue": 0x00008B, "darkcyan": 0x008B8B, "darkgoldenrod": 0xB8860B, "darkgray": 0xA9A9A9,
            "darkgreen": 0x006400, "darkgrey": 0xA9A9A9, "darkkhaki": 0xBDB76B, "darkmagenta": 0x8B008B,
            "darkolivegreen": 0x556B2F, "darkorange": 0xFF8C00, "darkorchid": 0x9932CC, "darkred": 0x8B0000,
            "darksalmon": 0xE9967A, "darkseagreen": 0x8FBC8F, "darkslateblue": 0x483D8B, "darkslategray": 0x2F4F4F,
            "darkslategrey": 0x2F4F4F, "darkturquoise": 0x00CED1, "darkviolet": 0x9400D3, "deeppink": 0xFF1493,
            "deepskyblue": 0x00BFFF, "dimgray": 0x696969, "dimgrey": 0x696969, "dodgerblue": 0x1E90FF,
            "firebrick": 0xB22222, "floralwhite": 0xFFFAF0, "forestgreen": 0x228B22, "fuchsia": 0xFF00FF,
            "gainsboro": 0xDCDCDC, "ghostwhite": 0xF8F8FF, "gold": 0xFFD700, "goldenrod": 0xDAA520, "gray": 0x808080,
            "green": 0x008000, "greenyellow": 0xADFF2F, "grey": 0x808080, "honeydew": 0xF0FFF0, "hotpink": 0xFF69B4,
            "indianred": 0xCD5C5C, "indigo": 0x4B0082, "ivory": 0xFFFFF0, "khaki": 0xF0E68C, "lavender": 0xE6E6FA,
            "lavenderblush": 0xFFF0F5, "lawngreen": 0x7CFC00, "lemonchiffon": 0xFFFACD, "lightblue": 0xADD8E6,
            "lightcoral": 0xF08080, "lightcyan": 0xE0FFFF, "lightgoldenrodyellow": 0xFAFAD2, "lightgray": 0xD3D3D3,
            "lightgreen": 0x90EE90, "lightgrey": 0xD3D3D3, "lightpink": 0xFFB6C1, "lightsalmon": 0xFFA07A,
            "lightseagreen": 0x20B2AA, "lightskyblue": 0x87CEFA, "lightslategray": 0x778899,
            "lightslategrey": 0x778899, "lightsteelblue": 0xB0C4DE, "lightyellow": 0xFFFFE0, "lime": 0x00FF00,
            "limegreen": 0x32CD32, "linen": 0xFAF0E6, "magenta": 0xFF00FF, "maroon": 0x800000,
            "mediumaquamarine": 0x66CDAA, "mediumblue": 0x0000CD, "mediumorchid": 0xBA55D3, "mediumpurple": 0x9370DB,
            "mediumseagreen": 0x3CB371, "mediumslateblue": 0x7B68EE, "mediumspringgreen": 0x00FA9A,
            "mediumturquoise": 0x48D1CC, "mediumvioletred": 0xC71585, "midnightblue": 0x191970,
            "mintcream": 0xF5FFFA, "mistyrose": 0xFFE4E1, "moccasin": 0xFFE4B5, "navajowhite": 0xFFDEAD,
            "navy": 0x000080, "oldlace": 0xFDF5E6, "olive": 0x808000, "olivedrab": 0x6B8E23, "orange": 0xFFA500,
            "orangered": 0xFF4500, "orchid": 0xDA70D6, "palegoldenrod": 0xEEE8AA, "palegreen": 0x98FB98,
            "paleturquoise": 0xAFEEEE, "palevioletred": 0xDB7093, "papayawhip": 0xFFEFD5, "peachpuff": 0xFFDAB9,
            "peru": 0xCD853F, "pink": 0xFFC0CB, "plum": 0xDDA0DD, "powderblue": 0xB0E0E6, "purple": 0x800080,
            "rebeccapurple": 0x663399, "red": 0xFF0000, "rosybrown": 0xBC8F8F, "royalblue": 0x4169E1,
            "saddlebrown": 0x8B4513, "salmon": 0xFA8072, "sandybrown": 0xF4A460, "seagreen": 0x2E8B57,
            "seashell": 0xFFF5EE, "sienna": 0xA0522D, "silver": 0xC0C0C0, "skyblue": 0x87CEEB, "slateblue": 0x6A5ACD,
            "slategray": 0x708090, "slategrey": 0x708090, "snow": 0xFFFAFA, "springgreen": 0x00FF7F,
            "steelblue": 0x4682B4, "tan": 0xD2B48C, "teal": 0x008080, "thistle": 0xD8BFD8, "tomato": 0xFF6347,
            "turquoise": 0x40E0D0, "violet": 0xEE82EE, "wheat": 0xF5DEB3, "white": 0xFFFFFF, "whitesmoke": 0xF5F5F5,
            "yellow": 0xFFFF00, "yellowgreen": 0x9ACD32
        ]
    }

    /// A statement the graphic draws, in the source's order.
    public enum Step: Equatable, Sendable {
        case message(Message)
        case note(Note)
        /// A block's start.
        case open(Section)
        /// `else`, `and` or `option` in the innermost block.
        case divider(Section)
        /// The innermost block's end.
        case close
        /// A `rect` block's start, with its color, if it can be read.
        case band(Color?)
        /// The innermost `rect` block's end.
        case bandEnd
        /// A participant's activation starts, by participant index: at the
        /// arrow of the message before it when nothing drawn comes between
        /// them, as for a `+` on it, and otherwise between the steps around
        /// it.
        case activate(Int)
        /// A participant's latest activation ends, as `activate` starts.
        case deactivate(Int)
    }

    public internal(set) var title = ""
    public internal(set) var participants: [Participant] = []
    public internal(set) var steps: [Step] = []

    /// The diagram source holds, why it isn't drawn, or nil when it isn't
    /// a sequence diagram.
    public static func read(_ source: String) -> Result<SequenceDiagram, NotDrawn>? {
        // A source this large isn't read far enough to know its type;
        // GraphDiagram.read explains it.
        if source.size > Mermaid.maxSource { return nil }
        let parts = Mermaid.read(source)
        guard parts.failure == "", Mermaid.firstWord(parts.header) == "sequenceDiagram" else { return nil }
        do {
            guard parts.header == "sequenceDiagram" else { throw NotDrawn("unexpected text after `sequenceDiagram`") }
            return .success(try Sequence.parse(parts.body, title: parts.title).full)
        } catch let notDrawn as NotDrawn {
            return .failure(notDrawn)
        } catch {
            return .failure(NotDrawn(String(describing: error)))
        }
    }

    /// value's lines: broken at each `<br/>`, trimmed, without empty ones.
    static func lines(_ value: String) -> [String] { FlowchartDiagram.lines(value) }
}
