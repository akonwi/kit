import SwiftUI

/// The flexible middle of a tool row: the chip at the leading edge and the
/// facts at the trailing edge, on one line that never outgrows the row. When
/// both don't fit, the chip keeps its width up to half the space, or more if
/// the facts are short, and each cuts what it can't show.
public struct ToolRowDetails: Layout {
    public var spacing: CGFloat

    public init(spacing: CGFloat) {
        self.spacing = spacing
    }

    /// The chip's and facts' widths within `width`, from their ideal widths.
    public static func widths(_ width: CGFloat, chip: CGFloat, facts: CGFloat, spacing: CGFloat) -> (chip: CGFloat, facts: CGFloat) {
        let gap = chip > 0 && facts > 0 ? spacing : 0
        guard chip + gap + facts > width else { return (chip, facts) }
        let room = max(0, width - gap)
        let chipWidth = min(chip, max(room / 2, room - facts))
        return (chipWidth, min(facts, room - chipWidth))
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let chip = subviews[0].sizeThatFits(.unspecified), facts = subviews[1].sizeThatFits(.unspecified)
        let ideal = chip.width + facts.width + (chip.width > 0 && facts.width > 0 ? spacing : 0)
        // It fills the width it's offered and, offered none, takes its own.
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        return CGSize(width: width, height: max(chip.height, facts.height))
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let chip = subviews[0].sizeThatFits(.unspecified), facts = subviews[1].sizeThatFits(.unspecified)
        let widths = Self.widths(bounds.width, chip: chip.width, facts: facts.width, spacing: spacing)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: widths.chip, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                          proposal: ProposedViewSize(width: widths.facts, height: bounds.height))
    }
}
