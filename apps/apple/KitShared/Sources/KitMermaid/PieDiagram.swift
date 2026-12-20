import Foundation

/// A Mermaid pie chart, preserving each value as written for labels and annotations.
public struct PieDiagram: Equatable, Sendable {
    public struct Slice: Equatable, Sendable {
        public let label: String
        public let rawValue: String
        /// Value in millionths, so rounding percentages does not depend on binary floats.
        public let value: Int
    }

    public let title: String
    public let showData: Bool
    public let slices: [Slice]
    public let total: Int

    public func percent(of slice: Slice) -> Int {
        (200 * slice.value + total) / (2 * total)
    }

    private static let slicePattern = try! NSRegularExpression(
        pattern: #"^\"([^\"\r\n]+)\"[ \t]*:[ \t]*([0-9]{1,9}(?:\.[0-9]{1,6})?)$"#
    )

    static func parse(_ parts: Mermaid.Parts) throws -> PieDiagram {
        let header = parts.header
        let showData = header == "pie showData" || Go.hasPrefix(header, "pie showData title ")
        let titlePrefix = showData ? "pie showData title " : "pie title "
        var titleSeen = Go.hasPrefix(header, titlePrefix)
        guard header == "pie" || header == "pie showData" || titleSeen else {
            throw NotDrawn("unexpected text after `pie`")
        }
        var title = titleSeen ? Go.trimSpace(String(header.dropFirst(titlePrefix.count))) : parts.title
        var slices: [Slice] = []
        var labels: Set<Data> = []
        var total = 0
        for line in parts.body {
            let trimmed = Go.trimSpace(line)
            if trimmed.isEmpty || Go.hasPrefix(trimmed, "%%") { continue }
            if Go.hasPrefix(trimmed, "title ") {
                let value = Go.trimSpace(String(trimmed.dropFirst(6)))
                if titleSeen || !slices.isEmpty {
                    throw NotDrawn("pie title must appear once before slices")
                }
                guard !value.isEmpty else { throw NotDrawn("unsupported pie line `\(trimmed)`") }
                title = value
                titleSeen = true
                continue
            }

            let text = trimmed as NSString
            let range = NSRange(location: 0, length: text.length)
            guard let match = slicePattern.firstMatch(in: trimmed, range: range), match.range == range else {
                throw NotDrawn("unsupported pie line `\(trimmed)`")
            }
            let label = Go.trimSpace(text.substring(with: match.range(at: 1)))
            let raw = text.substring(with: match.range(at: 2))
            guard !label.isEmpty else { throw NotDrawn("unsupported pie line `\(trimmed)`") }
            guard labels.insert(Data(label.utf8)).inserted else { throw NotDrawn("duplicate pie label `\(label)`") }
            guard slices.count < 12 else { throw NotDrawn("more than 12 pie slices") }
            let components = raw.split(separator: ".")
            let whole = Int(components[0]) ?? 0
            let fraction = components.count == 2 ? String(components[1]) : ""
            let value = whole * 1_000_000 + (Int(fraction + String(repeating: "0", count: 6 - fraction.count)) ?? 0)
            total += value
            slices.append(Slice(label: label, rawValue: raw, value: value))
        }
        guard total > 0 else { throw NotDrawn("a pie chart needs a positive total") }
        return PieDiagram(title: title, showData: showData, slices: slices, total: total)
    }
}
