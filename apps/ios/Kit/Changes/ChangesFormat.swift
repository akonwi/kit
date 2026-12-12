import Foundation
import KitClient

/// What the Changes target menu offers, and what it checks.
enum ChangesTarget: Equatable {
    case uncommitted
    case branch
    /// Neither: the pill names it, and nothing is checked.
    case other
}

/// How Changes and the session menu describe a diff in words.
enum ChangesFormat {
    /// The line under Changes in the session menu: the counts, or why
    /// there are none.
    @MainActor static func summary(_ diff: DiffState) -> String {
        if let error = diff.error { return error }
        if diff.catalog == nil || (diff.loading && (diff.files.isEmpty || diff.pendingTarget != nil)) { return "Loading…" }
        if diff.files.isEmpty { return empty(diff) }
        return [files(diff.files.count, more: diff.fileCursor != nil), lines(diff.additions, diff.deletions)]
            .compactMap { $0 }.joined(separator: "  ")
    }

    /// What an empty diff says.
    @MainActor static func empty(_ diff: DiffState) -> String {
        if diff.target == nil, let notice = diff.notice { return notice }
        return diff.target.map { $0.kind == "working_tree" } ?? true ? "Working tree is clean" : "No changes"
    }

    /// `1 file`, `4 files`, or `100+ files` while more are to come.
    static func files(_ count: Int, more: Bool) -> String {
        "\(count)\(more ? "+" : "") \(count == 1 && !more ? "file" : "files")"
    }

    /// `+48 −12`, either part left out when the server sent no count.
    static func lines(_ additions: Int?, _ deletions: Int?) -> String? {
        let parts = [additions.map { "+\($0)" }, deletions.map { "−\($0)" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The target pill's short name: Uncommitted, Branch, or what else is
    /// shown, as a comment's chip can open.
    static func pill(_ target: WireDiffTargetEntry?, selection: ChangesTarget) -> String {
        switch selection {
        case .uncommitted: return "Uncommitted"
        case .branch: return "Branch"
        case .other:
            guard let target else { return "Other" }
            if target.kind == "commit", let oid = target.metadata.abbreviatedOid, !oid.isEmpty { return oid }
            if target.kind == "branch", let base = target.metadata.baseRefName, !base.isEmpty { return "vs \(base)" }
            return target.metadata.label.isEmpty ? "Other" : target.metadata.label
        }
    }

    /// The line under Uncommitted in the target menu: its counts while it's shown.
    @MainActor static func uncommittedDetail(_ diff: DiffState, selection: ChangesTarget) -> String? {
        guard selection == .uncommitted, diff.pendingTarget == nil, !diff.files.isEmpty else { return nil }
        return [files(diff.files.count, more: diff.fileCursor != nil), lines(diff.additions, diff.deletions)]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// The line under Branch in the target menu: both refs, or why it's dimmed.
    static func branchDetail(_ branch: WireDiffTargetEntry?) -> String {
        guard let branch else { return "No base branch" }
        let metadata = branch.metadata
        if let ref = metadata.refName, let base = metadata.baseRefName { return "\(ref) vs \(base)" }
        return metadata.label
    }

    /// The working tree, from the server's targets.
    static func workingTree(in targets: [WireDiffTargetEntry]) -> WireDiffTargetEntry? {
        targets.first { $0.kind == "working_tree" }
    }

    /// This branch against its default base: the server lists it first.
    static func branch(in targets: [WireDiffTargetEntry]) -> WireDiffTargetEntry? {
        targets.first { $0.kind == "branch" }
    }

    /// Which of Uncommitted and Branch `target` is. A comparison neither
    /// names, or one shown before the targets are listed, is `.other`.
    static func selection(_ target: WireDiffTargetEntry?, observed: Bool,
                          branch: WireDiffTargetEntry?) -> ChangesTarget {
        guard let target else { return observed ? .other : .uncommitted }
        if target.kind == "working_tree" { return .uncommitted }
        if target.targetId == branch?.targetId { return .branch }
        return .other
    }

    /// A path's folder, with its slash, and its name: `Client/` and
    /// `HTTPClient.swift`.
    static func split(_ path: String) -> (folder: String, name: String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        return (String(path[...slash]), String(path[path.index(after: slash)...]))
    }

    /// Why a file shows no text.
    static func contentNote(_ file: WireDiffFileSummary) -> String {
        switch file.contentState {
        case "binary": "Binary file changed"
        case "conflict": "File has unresolved conflicts"
        case "intent_to_add": "Intent-to-add file has no textual diff"
        case "unsupported_transform": "File uses an unsupported content transform"
        case "unsupported_kind": "File kind is not available for textual diff"
        case "too_large": "File diff exceeds the configured limit"
        case "unavailable": "File diff is unavailable"
        default: "No textual changes"
        }
    }
}
