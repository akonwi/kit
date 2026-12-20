import Foundation

/// A Mermaid Gantt chart using whole UTC Gregorian days.
public struct GanttDiagram: Equatable, Sendable {
    public struct Day: Equatable, Comparable, Sendable {
        public let year: Int
        public let month: Int
        public let day: Int
        let date: Date

        public static func < (lhs: Day, rhs: Day) -> Bool { lhs.date < rhs.date }
        public var label: String { String(format: "%04d-%02d-%02d", year, month, day) }
    }

    public struct Section: Equatable, Sendable {
        public let name: String
        /// Position among section and task declarations in the source.
        public let declarationIndex: Int
    }

    public struct Task: Equatable, Sendable {
        public let label: String
        public let id: String?
        public let milestone: Bool
        public let start: Day
        public let end: Day
        public let section: Int?
        /// Position among section and task declarations in the source.
        public let declarationIndex: Int
    }

    public let title: String
    public let sections: [Section]
    public let tasks: [Task]

    static let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        value.locale = Locale(identifier: "en_US_POSIX")
        return value
    }()

    static func parse(_ parts: Mermaid.Parts) throws -> GanttDiagram {
        guard parts.header == "gantt" else { throw NotDrawn("unexpected text after `gantt`") }
        var title = parts.title
        var titleSeen = false
        var dateFormatSeen = false
        var declarationsStarted = false
        var declarationIndex = 0
        var sections: [Section] = []
        var tasks: [Task] = []
        var currentSection: Int?
        var taskIDs: [String: Int] = [:]

        for line in parts.body {
            let text = Go.trimSpace(line)
            if text.isEmpty || Go.hasPrefix(text, "%%") { continue }
            if let value = argument(text, after: "title") {
                guard !declarationsStarted, !titleSeen, !value.isEmpty else {
                    throw NotDrawn("expected a title before sections and tasks")
                }
                title = value
                titleSeen = true
                continue
            }
            if let value = argument(text, after: "dateFormat") {
                guard !declarationsStarted, !dateFormatSeen, value == "YYYY-MM-DD" else {
                    throw NotDrawn("only `dateFormat YYYY-MM-DD` before sections and tasks is supported")
                }
                dateFormatSeen = true
                continue
            }
            if let name = argument(text, after: "section") {
                declarationsStarted = true
                guard !name.isEmpty else { throw NotDrawn("a Gantt section needs a name") }
                sections.append(Section(name: name, declarationIndex: declarationIndex))
                currentSection = sections.count - 1
                declarationIndex += 1
                continue
            }

            declarationsStarted = true
            guard let colon = text.firstIndex(of: ":") else {
                throw NotDrawn("a Gantt task needs a label and a schedule")
            }
            let label = Go.trimSpace(String(text[..<colon]))
            let schedule = String(text[text.index(after: colon)...])
            guard !label.isEmpty, !Go.trimSpace(schedule).isEmpty else {
                throw NotDrawn("a Gantt task needs a label and a schedule")
            }
            let fields = schedule.split(separator: ",", omittingEmptySubsequences: false)
                .map { Go.trimSpace(String($0)) }
            guard fields.count >= 2 else { throw NotDrawn("a Gantt task needs a start and an end") }

            var offset = 0
            let milestone = fields.first == "milestone"
            if milestone { offset += 1 }
            let remaining = fields.count - offset
            guard remaining == 2 || remaining == 3 else {
                throw NotDrawn("a Gantt task needs a start and an end")
            }
            var id: String?
            if remaining == 3 {
                let candidate = fields[offset]
                guard validID(candidate) else { throw NotDrawn("invalid Gantt task ID") }
                guard taskIDs[candidate] == nil else { throw NotDrawn("duplicate Gantt task ID") }
                id = candidate
                offset += 1
            }
            let startText = fields[offset], endText = fields[offset + 1]
            let start: Day
            if let dependency = argument(startText, after: "after") {
                guard validID(dependency), let task = taskIDs[dependency] else {
                    throw NotDrawn("invalid Gantt task start")
                }
                start = tasks[task].end
            } else {
                guard let parsed = day(startText) else { throw NotDrawn("invalid Gantt task start") }
                start = parsed
            }

            let end: Day
            if let parsed = day(endText) {
                end = parsed
            } else if let duration = duration(endText) {
                if duration == 0 && !milestone { throw NotDrawn("invalid Gantt task end") }
                guard let advanced = add(days: duration, to: start) else {
                    throw NotDrawn("invalid Gantt task end")
                }
                end = advanced
            } else {
                throw NotDrawn("invalid Gantt task end")
            }
            if milestone && end != start { throw NotDrawn("a milestone must have zero duration") }
            if !milestone && end <= start { throw NotDrawn("a Gantt task must end after it starts") }
            guard tasks.count < 36 else { throw NotDrawn("more than 36 Gantt tasks") }
            let task = Task(label: label, id: id, milestone: milestone, start: start, end: end,
                            section: currentSection, declarationIndex: declarationIndex)
            tasks.append(task)
            if let id { taskIDs[id] = tasks.count - 1 }
            declarationIndex += 1
        }
        guard !tasks.isEmpty else { throw NotDrawn("a Gantt chart needs at least one task") }
        let first = tasks.map(\.start).min()!, last = tasks.map(\.end).max()!
        guard days(from: first, to: last) <= 3660 else {
            throw NotDrawn("the Gantt chart spans more than 3660 days")
        }
        return GanttDiagram(title: title, sections: sections, tasks: tasks)
    }

    private static func argument(_ text: String, after keyword: String) -> String? {
        guard Go.hasPrefix(text, keyword) else { return nil }
        let end = text.index(text.startIndex, offsetBy: keyword.count)
        guard end == text.endIndex || text[end] == " " || text[end] == "\t" else { return nil }
        return Go.trimSpace(String(text[end...]))
    }

    private static func validID(_ value: String) -> Bool {
        guard let first = value.unicodeScalars.first,
              first == "_" || (first.value >= 65 && first.value <= 90) || (first.value >= 97 && first.value <= 122),
              !["done", "active", "crit", "milestone"].contains(value) else { return false }
        return value.unicodeScalars.dropFirst().allSatisfy {
            $0 == "_" || $0 == "-" || ($0.value >= 48 && $0.value <= 57) ||
                ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122)
        }
    }

    private static func day(_ text: String) -> Day? {
        let fields = text.split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0].count == 4, fields[1].count == 2, fields[2].count == 2,
              fields.allSatisfy({ $0.allSatisfy(\.isNumber) }),
              let year = Int(fields[0]), let month = Int(fields[1]), let day = Int(fields[2]),
              (1900...2200).contains(year),
              let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let read = calendar.dateComponents([.year, .month, .day], from: date)
        guard read.year == year, read.month == month, read.day == day else { return nil }
        return Day(year: year, month: month, day: day, date: date)
    }

    private static func duration(_ text: String) -> Int? {
        guard text.count >= 2, let unit = text.last, unit == "d" || unit == "w" else { return nil }
        let digits = text.dropLast()
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let value = Int(digits),
              value > 0 || text == "0d" else { return nil }
        let (days, overflow) = value.multipliedReportingOverflow(by: unit == "w" ? 7 : 1)
        return !overflow && days <= 3660 ? days : nil
    }

    public static func add(days: Int, to day: Day) -> Day? {
        guard let date = calendar.date(byAdding: .day, value: days, to: day.date) else { return nil }
        let value = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = value.year, let month = value.month, let number = value.day else { return nil }
        return Day(year: year, month: month, day: number, date: date)
    }

    public static func days(from: Day, to: Day) -> Int {
        calendar.dateComponents([.day], from: from.date, to: to.date).day ?? 0
    }
}
