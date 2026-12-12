import SwiftUI

/// The Diff pane's target control: Uncommitted and Branch. When the pane
/// shows anything else, as a note's chip can open (an older commit, or
/// this branch against another base), neither is selected and a label
/// after them names it.
struct DiffTargetToggle: View {
    @Environment(\.mica) private var theme
    let model: DiffState
    let choose: (WireDiffTargetEntry) -> Void

    var body: some View {
        let targets = model.catalog?.targets ?? []
        let workingTree = DiffTargetChoices.workingTree(in: targets)
        let branch = DiffTargetChoices.branch(in: targets)
        // A switch selects its segment at once, before its diff arrives.
        let shown = model.pendingTarget ?? model.target
        let current = DiffTargetChoices.selection(shown, observed: model.pendingTarget != nil || model.observation != nil, branch: branch)
        HStack(spacing: 8) {
            HeaderToggle {
                HeaderToggleSegment(selected: current == .workingTree, action: { if let workingTree { choose(workingTree) } }) {
                    Text("Uncommitted")
                }
                .help("Show uncommitted changes")
                .accessibilityLabel("Uncommitted changes")
                HeaderToggleSegment(selected: current == .branch, dimmed: branch == nil, action: { if let branch { choose(branch) } }) {
                    Text("Branch")
                }
                .help(branch.map(DiffTargetChoices.comparison) ?? DiffTargetChoices.noBranch)
                .accessibilityLabel("Branch")
                .accessibilityValue(branch.map(DiffTargetChoices.comparison) ?? DiffTargetChoices.noBranch)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Diff target")
            if current == .other {
                let name = shown.map(DiffTargetChoices.comparison) ?? DiffTargetChoices.captured
                DiffTargetName(target: shown, fallback: DiffTargetChoices.captured)
                    .help(name)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Showing \(name)")
                    .layoutPriority(-1)
            }
        }
    }
}

/// What the Diff pane's target toggle shows as chosen.
enum DiffTargetSelection: Equatable {
    case workingTree
    case branch
    /// Neither: the label after the toggle names it.
    case other
}

/// The catalog as the Diff header offers it: the working tree, and this
/// branch against its default base.
@MainActor enum DiffTargetChoices {
    static let noBranch = "No base branch to compare with"
    static let captured = "Captured target"

    static func workingTree(in targets: [WireDiffTargetEntry]) -> WireDiffTargetEntry? {
        targets.first { $0.kind == "working_tree" }
    }

    /// This branch against its default base: the server lists it first.
    static func branch(in targets: [WireDiffTargetEntry]) -> WireDiffTargetEntry? {
        targets.first { $0.kind == "branch" }
    }

    static func selection(_ target: WireDiffTargetEntry?, observed: Bool,
                          branch: WireDiffTargetEntry?) -> DiffTargetSelection {
        guard let target else { return observed ? .other : .workingTree }
        if target.kind == "working_tree" { return .workingTree }
        if target.targetId == branch?.targetId { return .branch }
        return .other
    }

    /// A target in full: a branch comparison by both refs, a commit by its
    /// hash and subject.
    static func comparison(_ target: WireDiffTargetEntry) -> String {
        let metadata = target.metadata
        if target.kind == "branch", let ref = metadata.refName, let base = metadata.baseRefName {
            return "\(ref) vs \(base)"
        }
        if target.kind == "commit", let oid = metadata.abbreviatedOid, let subject = metadata.subject {
            return "\(oid) \(subject)"
        }
        return DiffTargetName.label(target) ?? "Other target"
    }
}

/// The ⋯ menu at the end of the Diff pane's header: wrapping, then the
/// layout. Side by side is dimmed with the reason when the tile is too
/// narrow. A pick applies and closes.
struct DiffViewMenu: View {
    let model: DiffState
    let theme: MicaTheme
    let splitFits: Bool
    let dismiss: () -> Void
    @State private var hovered: Int?

    static let width: CGFloat = 188
    static let rowHeight: CGFloat = 26
    static let narrowNote = "Tile is too narrow"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            item(0, "Wrap lines", checked: model.wrapLines) { model.wrapLines.toggle() }
            Rule().padding(.vertical, 4)
            item(1, DiffLayout.unified.rawValue, checked: model.layout == .unified) { model.layout = .unified }
            item(2, DiffLayout.split.rawValue, checked: model.layout == .split,
                 note: splitFits ? nil : Self.narrowNote) { model.layout = .split }
        }
        .padding(4)
        .frame(width: Self.width)
        .foregroundStyle(theme.text)
        .background(theme.surface)
        .popoverCard(theme)
        .accessibilityLabel("View options")
    }

    private func item(_ index: Int, _ title: String, checked: Bool, note: String? = nil,
                      action: @escaping () -> Void) -> some View {
        Button {
            dismiss()
            action()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                IconView(.check, size: 10)
                    .opacity(checked && note == nil ? 1 : 0).frame(width: 12)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.kit(size: 12))
                        .foregroundStyle(note == nil ? theme.text : theme.muted.opacity(0.7))
                    if let note { Text(note).font(.kit(size: 11)).foregroundStyle(theme.muted) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: note == nil ? Self.rowHeight : 40)
            .background(note == nil && hovered == index ? theme.accent.opacity(0.18) : .clear,
                        in: RoundedRectangle(cornerRadius: 3))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(note != nil)
        .onHover { hovered = $0 ? index : (hovered == index ? nil : hovered) }
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
