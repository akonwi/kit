import Foundation
import KitClient
import Testing
@testable import Kit

@MainActor
struct ChangesFormatTests {
    @Test func countsReadAsTheMenuAndSummaryShowThem() {
        #expect(ChangesFormat.files(1, more: false) == "1 file")
        #expect(ChangesFormat.files(4, more: false) == "4 files")
        #expect(ChangesFormat.files(100, more: true) == "100+ files")
        #expect(ChangesFormat.lines(48, 12) == "+48 −12")
        #expect(ChangesFormat.lines(3, nil) == "+3")
        #expect(ChangesFormat.lines(nil, nil) == nil)
    }

    @Test func aPathSplitsIntoItsFolderAndName() {
        #expect(ChangesFormat.split("Client/HTTPClient.swift") == ("Client/", "HTTPClient.swift"))
        #expect(ChangesFormat.split("apps/ios/Kit/Theme.swift") == ("apps/ios/Kit/", "Theme.swift"))
        #expect(ChangesFormat.split("README.md") == ("", "README.md"))
    }

    @Test func thePillNamesUncommittedBranchOrWhatElseIsShown() throws {
        let working = try Self.target(kind: "working_tree", label: "Working tree")
        let branch = try Self.target(kind: "branch", label: "fix/sse-resume vs main", ref: "fix/sse-resume", base: "main")
        let other = try Self.target(kind: "branch", label: "fix/sse-resume vs release", ref: "fix/sse-resume", base: "release", id: "difftarget_release")
        let commit = try Self.target(kind: "commit", label: "a41c9e2  fix(client): keep the event cursor",
                                     subject: "fix(client): keep the event cursor", oid: "a41c9e2")
        let targets = [working, branch, other, commit]
        #expect(ChangesFormat.workingTree(in: targets)?.targetId == working.targetId)
        #expect(ChangesFormat.branch(in: targets)?.targetId == branch.targetId)

        let cases: [(WireDiffTargetEntry?, Bool, ChangesTarget, String)] = [
            (nil, false, .uncommitted, "Uncommitted"),
            (working, true, .uncommitted, "Uncommitted"),
            (branch, true, .branch, "Branch"),
            (other, true, .other, "vs release"),
            (commit, true, .other, "a41c9e2"),
            (nil, true, .other, "Other"),
        ]
        for (target, observed, selection, pill) in cases {
            let found = ChangesFormat.selection(target, observed: observed, branch: branch)
            #expect(found == selection)
            #expect(ChangesFormat.pill(target, selection: found) == pill)
        }
    }

    @Test func theMenuDescribesBranchOrWhyItIsDimmed() throws {
        let branch = try Self.target(kind: "branch", label: "fix/sse-resume vs main", ref: "fix/sse-resume", base: "main")
        let unnamed = try Self.target(kind: "branch", label: "this branch vs main")
        #expect(ChangesFormat.branchDetail(branch) == "fix/sse-resume vs main")
        #expect(ChangesFormat.branchDetail(unnamed) == "this branch vs main")
        #expect(ChangesFormat.branchDetail(nil) == "No base branch")
    }

    static func target(kind: String, label: String, subject: String? = nil, oid: String? = nil,
                       ref: String? = nil, base: String? = nil, id: String? = nil) throws -> WireDiffTargetEntry {
        let endpoint = #"{"kind":"working_tree"}"#
        var metadata = "\"label\":\"\(label)\""
        if let subject { metadata += ",\"subject\":\"\(subject)\"" }
        if let oid { metadata += ",\"abbreviatedOid\":\"\(oid)\"" }
        if let ref { metadata += ",\"refName\":\"\(ref)\"" }
        if let base { metadata += ",\"baseRefName\":\"\(base)\"" }
        let json = "{\"reference\":\"\(kind)\",\"targetId\":\"\(id ?? "difftarget_\(kind)")\",\"kind\":\"\(kind)\",\"base\":\(endpoint),\"head\":\(endpoint),\"metadata\":{\(metadata)}}"
        return try JSONDecoder().decode(WireDiffTargetEntry.self, from: Data(json.utf8))
    }
}
