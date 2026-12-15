import Foundation

/// What a tool call's row shows, apart from how a platform draws it. An app
/// makes one from its own record of the call.
public struct ToolCallRowModel: Identifiable, Equatable, Sendable {
    /// Where the call is.
    public enum Status: Equatable, Sendable {
        /// Running: the row shows a spinner.
        case running
        /// Declined or skipped before it ran.
        case notRun
        case failed
        case finished
        /// A background task that ran out of time.
        case timedOut
        /// A background task that was stopped or interrupted.
        case stopped
    }

    /// A short result beside the chip, such as a count or an exit code.
    public struct Fact: Equatable, Sendable {
        public enum Tone: Equatable, Sendable {
            case muted, text, success, danger
        }

        public var text: String
        public var tone: Tone
        /// Counts and codes are monospaced and never cut; prose is cut at
        /// its end.
        public var monospaced: Bool

        public init(text: String, tone: Tone = .muted, monospaced: Bool = true) {
            self.text = text
            self.tone = tone
            self.monospaced = monospaced
        }
    }

    /// The call's arguments in a mono chip.
    public struct Chip: Equatable, Sendable {
        public var text: String
        /// Whether a cut chip drops its start rather than its end, as a path
        /// does to keep the file name.
        public var cutsHead: Bool

        public init(text: String, cutsHead: Bool = false) {
            self.text = text
            self.cutsHead = cutsHead
        }
    }

    /// When the call started and, once it has, finished.
    public struct Timing: Equatable, Sendable {
        public var started: Date
        public var finished: Date?
        /// Whether a running call shows a clock, such as 1:24, on every
        /// platform, as a background task's row does.
        public var clock: Bool

        public init(started: Date, finished: Date? = nil, clock: Bool = false) {
            self.started = started
            self.finished = finished
            self.clock = clock
        }

        /// A running clock: "1:24", or "1:02:05" past an hour.
        public static func clock(_ interval: TimeInterval) -> String {
            let seconds = Int(max(0, interval))
            if seconds < 3600 { return "\(seconds / 60):" + String(format: "%02d", seconds % 60) }
            return "\(seconds / 3600):" + String(format: "%02d:%02d", seconds % 3600 / 60, seconds % 60)
        }

        /// A duration as a transcript shows it: "<1s", "8s", "1m 12s", "2h 5m".
        public static func format(_ interval: TimeInterval) -> String {
            let seconds = Int(max(0, interval))
            if seconds < 1 { return "<1s" }
            if seconds < 60 { return "\(seconds)s" }
            if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
            return "\(seconds / 3600)h \(seconds % 3600 / 60)m"
        }
    }

    public var id: String
    public var title: String
    /// The icon of a finished call; a running, unrun, or failed call shows
    /// its status instead.
    public var icon: ConversationIcon
    public var status: Status
    /// Whether the call failed, which a batch's header counts, even when the
    /// row shows it as running or not run.
    public var failed: Bool
    public var chip: Chip?
    /// Muted text after the chip, such as a background task's command.
    public var note: String?
    public var facts: [Fact]
    /// Whether the row opens a detail beneath itself.
    public var expandable: Bool
    /// The call's times, for a row that shows how long it ran when it has no
    /// facts; nil for one that doesn't. Only the Mac shows them.
    public var timing: Timing?
    /// The title's tone, or nil for the row's usual one.
    public var titleTone: Fact.Tone?

    /// - Parameter failed: Whether the call failed; nil when only a failed
    ///   status says so.
    public init(id: String, title: String, icon: ConversationIcon, status: Status, failed: Bool? = nil,
                chip: Chip? = nil, note: String? = nil, facts: [Fact] = [], expandable: Bool = false,
                timing: Timing? = nil, titleTone: Fact.Tone? = nil) {
        self.note = note
        self.titleTone = titleTone
        self.id = id
        self.title = title
        self.icon = icon
        self.status = status
        self.failed = failed ?? (status == .failed)
        self.chip = chip
        self.facts = facts
        self.expandable = expandable
        self.timing = timing
    }
}

/// What a tool row's chip opens, which the app supplies: its file, session,
/// agent, or anything else the app can show.
public struct ToolCallChipLink {
    /// What opening it does, said to accessibility and shown as the Mac's
    /// tooltip, such as "Open notes.md".
    public var label: String
    /// The chip's accessibility identifier, for UI tests.
    public var identifier: String?
    public var open: @MainActor () -> Void

    public init(label: String, identifier: String? = nil, open: @escaping @MainActor () -> Void) {
        self.label = label
        self.identifier = identifier
        self.open = open
    }
}

/// How a batch of consecutive tool calls presents.
public enum ToolBatchDisclosure: Equatable, Sendable {
    /// A lone call: its row with no header.
    case single
    /// Consecutive calls under a disclosure header, showing their rows when
    /// expanded.
    case group(expanded: Bool)

    /// Groups larger than this collapse unless the person chose otherwise.
    public static let collapseThreshold = 5

    /// A batch of `count` calls. A group is open through the threshold, live
    /// or finished, and collapsed above it; `expanded` is the person's
    /// choice, which wins, or nil to follow that default.
    public init(count: Int, expanded: Bool?) {
        if count > 1 {
            self = .group(expanded: expanded ?? (count <= Self.collapseThreshold))
        } else {
            self = .single
        }
    }

    /// Whether the batch's rows are visible.
    public var showsRows: Bool {
        switch self {
        case .single: true
        case .group(let expanded): expanded
        }
    }
}
