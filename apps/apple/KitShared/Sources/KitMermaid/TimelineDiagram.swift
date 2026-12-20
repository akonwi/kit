import Foundation

/// A Mermaid timeline, with periods and their events in source order.
public struct TimelineDiagram: Equatable, Sendable {
    public struct Section: Equatable, Sendable {
        public let name: String
        /// Position among section and period declarations in the source.
        public let declarationIndex: Int
    }

    public struct Period: Equatable, Sendable {
        public let label: String
        /// Flat indexes into `events`, in source order.
        public var events: [Int]
        public let section: Int?
        /// Position among section and period declarations in the source.
        public let declarationIndex: Int
    }

    public struct Event: Equatable, Sendable {
        public let text: String
        /// Index of the period this event belongs to.
        public let period: Int
    }

    public let title: String
    public let sections: [Section]
    public let periods: [Period]
    public let events: [Event]

    static func parse(_ parts: Mermaid.Parts) throws -> TimelineDiagram {
        guard parts.header == "timeline" else { throw NotDrawn("unexpected text after `timeline`") }
        var title = parts.title
        var titleSeen = false
        var rowsStarted = false
        var declarationIndex = 0
        var sections: [Section] = []
        var periods: [Period] = []
        var events: [Event] = []
        var currentSection: Int?
        var latestPeriod: Int?

        for line in parts.body {
            let text = Go.trimSpace(line)
            if text.isEmpty || Go.hasPrefix(text, "%%") { continue }
            if let value = argument(text, after: "title") {
                guard !rowsStarted, !titleSeen, !value.isEmpty else {
                    throw NotDrawn("expected a Timeline title before sections and periods")
                }
                title = value
                titleSeen = true
                continue
            }
            if let name = argument(text, after: "section") {
                rowsStarted = true
                guard !name.isEmpty else { throw NotDrawn("a Timeline section needs a name") }
                sections.append(Section(name: name, declarationIndex: declarationIndex))
                currentSection = sections.count - 1
                latestPeriod = nil
                declarationIndex += 1
                continue
            }

            rowsStarted = true
            let fields = splitFields(text).map(Go.trimSpace)
            if fields.count > 1, fields[0].isEmpty {
                guard let period = latestPeriod else {
                    throw NotDrawn("a Timeline continuation needs a preceding period")
                }
                for eventText in fields.dropFirst() {
                    try appendEvent(eventText, period: period, periods: &periods, events: &events)
                }
                continue
            }

            let label = fields[0]
            // A nonblank line cannot produce an empty bare period. An empty first
            // field is therefore only the continuation form handled above.
            guard !label.isEmpty else {
                throw NotDrawn("a Timeline continuation needs a preceding period")
            }
            guard periods.count < 24 else { throw NotDrawn("more than 24 Timeline periods") }
            let period = periods.count
            periods.append(Period(label: label, events: [], section: currentSection,
                                  declarationIndex: declarationIndex))
            latestPeriod = period
            declarationIndex += 1
            for eventText in fields.dropFirst() {
                try appendEvent(eventText, period: period, periods: &periods, events: &events)
            }
        }
        guard !periods.isEmpty else { throw NotDrawn("a Timeline needs at least one period") }
        return TimelineDiagram(title: title, sections: sections, periods: periods, events: events)
    }

    private static func appendEvent(_ text: String, period: Int, periods: inout [Period],
                                    events: inout [Event]) throws {
        guard !text.isEmpty else { throw NotDrawn("a Timeline event needs text") }
        guard events.count < 48 else { throw NotDrawn("more than 48 Timeline events") }
        periods[period].events.append(events.count)
        events.append(Event(text: text, period: period))
    }

    private static func argument(_ text: String, after keyword: String) -> String? {
        guard Go.hasPrefix(text, keyword) else { return nil }
        let end = text.index(text.startIndex, offsetBy: keyword.count)
        guard end == text.endIndex || text[end] == " " || text[end] == "\t" else { return nil }
        return Go.trimSpace(String(text[end...]))
    }

    /// Splits at a colon when either neighbor is ASCII horizontal whitespace,
    /// or when the colon is the first or last character. Colons inside values,
    /// such as `09:30`, remain part of the value.
    private static func splitFields(_ text: String) -> [String] {
        let scalars = text.unicodeScalars
        var fields: [String] = []
        var start = scalars.startIndex
        var index = scalars.startIndex
        while index < scalars.endIndex {
            guard scalars[index] == ":" else {
                index = scalars.index(after: index)
                continue
            }
            let next = scalars.index(after: index)
            let beforeSpace = index > scalars.startIndex && (scalars[scalars.index(before: index)] == " " ||
                                                              scalars[scalars.index(before: index)] == "\t")
            let afterSpace = next < scalars.endIndex && (scalars[next] == " " || scalars[next] == "\t")
            if index == scalars.startIndex || next == scalars.endIndex || beforeSpace || afterSpace {
                fields.append(String(text[start..<index]))
                start = next
            }
            index = next
        }
        fields.append(String(text[start...]))
        return fields
    }
}
