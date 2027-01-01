import KitConversationUI
import KitTranscript

extension MarkdownCalloutKind {
    public init(_ kind: Callout.Kind) {
        switch kind {
        case .note: self = .note
        case .tip: self = .tip
        case .important: self = .important
        case .warning: self = .warning
        case .caution: self = .caution
        }
    }
}
