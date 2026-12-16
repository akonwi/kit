import AppKit
@preconcurrency import CodeEditSourceEditor
import Foundation
import SwiftUI
import Testing
@testable import Kit

enum DiffTestData {
    static let observation = #"{"sessionId":"session_test","target":{"id":"difftarget_test","workspaceId":"workspace_test","kind":"working_tree","repositoryPath":"/tmp","base":{"kind":"commit","oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"head":{"kind":"working_tree"}},"revision":"diffrev_test","head":{"state":"commit","oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"indexSummary":"index_test","complete":true,"omissions":[]}"#
    static let file = #"{"path":"main.swift","fileRevision":"diff_file_test","change":"modified","old":{"kind":"regular","mode":33188},"new":{"kind":"regular","mode":33188},"contentState":"text","additions":1,"deletions":1}"#
    static let hunk = #"{"oldStart":1,"oldCount":3,"newStart":1,"newCount":3,"continuedBefore":false,"continuedAfter":false,"lines":[{"kind":"context","oldLine":1,"newLine":1,"content":"func greet() {","hasTerminatingLF":true},{"kind":"deletion","oldLine":2,"content":"    print(\"Hello\")","hasTerminatingLF":true},{"kind":"addition","newLine":2,"content":"    print(\"Bonjour 🌿\")","hasTerminatingLF":true},{"kind":"context","oldLine":3,"newLine":3,"content":"}","hasTerminatingLF":true}]}"#
    static var pageJSON: String { "{\"observation\":\(observation),\"file\":\(file),\"computation\":{\"state\":\"complete\"},\"hunks\":[\(hunk)]}" }
    static func page() throws -> WireFileDiffPage { try JSONDecoder().decode(WireFileDiffPage.self, from: Data(pageJSON.utf8)) }
    static func document() throws -> DiffDocument {
        let page = try page(); return DiffDocument(observation: page.observation, file: page.file, hunks: page.hunks!)
    }
    static func catalog() throws -> WireDiffTargetCatalog {
        try JSONDecoder().decode(WireDiffTargetCatalog.self, from: Data(#"{"sessionId":"session_test","workspaceId":"workspace_test","targets":[{"reference":"difftargetref_test.opaque","targetId":"difftarget_test","kind":"working_tree","base":{"kind":"commit","oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"head":{"kind":"working_tree"},"metadata":{"label":"Working tree"}}],"diagnostics":[]}"#.utf8))
    }
}

actor DiffTestClient: DiffClient, AnnotationClient {
    let serverID = "test"
    let isDemo = false
    var reads: [WireReadFileDiffInput] = []
    var observations: [WireObserveDiffInput] = []
    var longLines = false
    func setLongLines() { longLines = true }
    var multipleFiles = false
    func setMultipleFiles() { multipleFiles = true }
    /// Twenty files of forty lines each, enough to fill several screens.
    var tallFiles = false
    func setTallFiles() { tallFiles = true }
    static func tallHunk() -> String {
        let lines = (1...40).map { line in
            line % 5 == 0
                ? #"{"kind":"addition","newLine":\#(line),"content":"let value\#(line) = \#(line)","hasTerminatingLF":true}"#
                : #"{"kind":"context","oldLine":\#(line),"newLine":\#(line),"content":"let value\#(line) = \#(line)","hasTerminatingLF":true}"#
        }
        return #"{"oldStart":1,"oldCount":40,"newStart":1,"newCount":40,"continuedBefore":false,"continuedAfter":false,"lines":[\#(lines.joined(separator: ","))]}"#
    }
    var revision = "diffrev_test"
    func advanceRevision() { revision = "diffrev_updated" }
    /// Files whose content differs from the first revision.
    var changed: Set<String> = []
    func change(_ path: String) { changed.insert(path); advanceRevision() }
    func page(path: String = "main.swift") throws -> WireFileDiffPage {
        try JSONDecoder().decode(WireFileDiffPage.self, from: Data(DiffTestData.pageJSON
            .replacingOccurrences(of: DiffTestData.hunk, with: tallFiles ? Self.tallHunk() : DiffTestData.hunk)
            .replacingOccurrences(of: "diff_file_test", with: changed.contains(path) ? "diff_file_changed" : "diff_file_test").replacingOccurrences(of: "diffrev_test", with: revision).replacingOccurrences(of: "main.swift", with: path).replacingOccurrences(of: "Bonjour 🌿", with: longLines ? String(repeating: "Long greeting ", count: 18) : "Bonjour 🌿").utf8))
    }
    var repeatCursor = false
    var slow = false
    func setRepeatCursor() { repeatCursor = true }
    func setSlow() { slow = true }
    /// A path whose reads wait while it is set.
    var heldPath: String?
    func holdReads(of path: String?) { heldPath = path }
    /// Observations wait while held, so a switch can be watched mid-way.
    var holdObserve = false
    func setHoldObserve(_ hold: Bool) { holdObserve = hold }
    /// Waits while `held` is true, and fails a test that never releases it
    /// rather than hanging the suite.
    private func wait(while held: () -> Bool) async throws {
        let deadline = ContinuousClock.now + eventuallyLimit
        while held() {
            guard ContinuousClock.now < deadline else {
                Issue.record("A held request was still held after \(eventuallyLimit)")
                throw ClientError.http(504)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
    func annotations(_ session: String) async throws -> [FileAnnotation] { [] }
    func createAnnotation(_ session: String, input: WireCreateAnnotationInput) async throws -> FileAnnotation { throw ClientError.http(503) }
    func updateAnnotation(_ session: String, input: WireUpdateAnnotationInput) async throws -> FileAnnotation { throw ClientError.http(503) }
    func deleteAnnotation(_ session: String, id: UInt64) async throws {}
    /// A catalog to list instead of the test data's, and how often it was listed.
    var catalogJSON: String?
    var catalogLists = 0
    func setCatalog(_ json: String) { catalogJSON = json }
    func diffTargets(_ session: String) async throws -> WireDiffTargetCatalog {
        catalogLists += 1
        guard let catalogJSON else { return try DiffTestData.catalog() }
        return try JSONDecoder().decode(WireDiffTargetCatalog.self, from: Data(catalogJSON.utf8))
    }
    func observeDiff(_ session: String, input: WireObserveDiffInput) async throws -> WireWorkingTreePage {
        observations.append(input)
        try await wait { holdObserve }
        let page = try page()
        if tallFiles {
            return .init(observation: page.observation, files: try (0..<20).map { try self.page(path: "Sources/File\($0).swift").file }, nextCursor: nil)
        }
        return .init(observation: page.observation, files: input.cursor == nil ? (multipleFiles ? [page.file, try self.page(path: "greeting.swift").file] : [page.file]) : [], nextCursor: input.cursor == nil ? "files-next" : nil)
    }
    func readDiff(_ session: String, input: WireReadFileDiffInput) async throws -> WireFileDiffPage {
        reads.append(input)
        if slow { try await Task.sleep(for: .milliseconds(150)) }
        try await wait { heldPath == input.path }
        let page = try page(path: input.path)
        return .init(observation: page.observation, file: page.file, computation: page.computation,
            hunks: page.hunks, nextCursor: repeatCursor ? "repeated" : nil)
    }
}

struct DiffTests {
    @Test func semanticRowsKeepOldAndNewCoordinates() throws {
        let document = try DiffTestData.document()
        #expect(document.rows.map(\.kind) == ["context", "deletion", "addition", "context"])
        #expect(document.rows.map(\.oldLine) == [1, 2, nil, 3])
        #expect(document.rows.map(\.newLine) == [1, nil, 2, 3])
        let old = try #require(document.anchor(rows: 1...1, side: "old")?.workingTreeDiff)
        #expect(old.side == "old" && old.startLine == 2 && old.endLine == 2)
        #expect(old.targetRevision == "diffrev_test" && old.fileRevision == "diff_file_test")
        let new = try #require(document.anchor(rows: 0...3, side: "new"))
        #expect(new.workingTreeDiff?.startLine == 1 && new.workingTreeDiff?.endLine == 3)
        #expect(document.range(new) == 0...3)
        #expect(document.anchor(rows: 1...1, side: "new") == nil)
    }

    @Test func hunksAreSplitByAGapRowAndRangesStopAtIt() throws {
        let first = try DiffTestData.document()
        let later = DiffTestData.hunk.replacingOccurrences(of: #""oldStart":1,"oldCount":3,"newStart":1,"newCount":3"#,
            with: #""oldStart":20,"oldCount":1,"newStart":20,"newCount":1"#)
            .replacingOccurrences(of: #""oldLine":1,"newLine":1"#, with: #""oldLine":20,"newLine":20"#)
            .replacingOccurrences(of: #""oldLine":2,"#, with: #""oldLine":21,"#)
            .replacingOccurrences(of: #""newLine":2,"#, with: #""newLine":21,"#)
            .replacingOccurrences(of: #""oldLine":3,"newLine":3"#, with: #""oldLine":22,"newLine":22"#)
        let second = try JSONDecoder().decode(WireDiffHunk.self, from: Data(later.utf8))
        let page = try DiffTestData.page()
        let document = DiffDocument(observation: first.observation, file: first.file, hunks: page.hunks! + [second])
        #expect(document.rows.map(\.kind) == ["context", "deletion", "addition", "context",
                                               "hunk", "context", "deletion", "addition", "context"])
        #expect(document.rows[4].text == "⋯")
        #expect(document.rows[4].oldLine == nil && document.rows[4].newLine == nil)
        #expect(document.anchor(rows: 3...5, side: "new") == nil)
    }

    @MainActor @Test func headerCountsAndFileNotesFollowTheTUI() throws {
        #expect(ReviewPane.fileCount(1, more: false) == "1 file")
        #expect(ReviewPane.fileCount(3, more: false) == "3 files")
        #expect(ReviewPane.fileCount(200, more: true) == "200+ files")
        let text = try DiffTestData.document().file
        func file(_ state: String) throws -> WireDiffFileSummary {
            try JSONDecoder().decode(WireDiffFileSummary.self, from: Data(DiffTestData.file
                .replacingOccurrences(of: #""contentState":"text""#, with: "\"contentState\":\"\(state)\"").utf8))
        }
        #expect(text.contentState == "text")
        #expect(ReviewPane.contentNote(try file("binary")) == "Binary file changed")
        #expect(ReviewPane.contentNote(try file("conflict")) == "File has unresolved conflicts")
        #expect(ReviewPane.contentNote(try file("too_large")) == "File diff exceeds the configured limit")
        #expect(!DiffState.splitFits(639) && DiffState.splitFits(640))
        // Totals add up what the server counted, and are absent when it
        // counted nothing.
        let model = DiffState()
        model.files = [text, try file("text")]
        #expect(model.additions == 2 && model.deletions == 2)
        model.files = [try JSONDecoder().decode(WireDiffFileSummary.self, from: Data(DiffTestData.file
            .replacingOccurrences(of: #","additions":1,"deletions":1"#, with: "").utf8))]
        #expect(model.additions == nil && model.deletions == nil)
    }

    @Test func serverRefusalsReadInTheTUIsWords() {
        #expect(DiffReadError(code: "not_repository").errorDescription == "Not a git repository")
        #expect(DiffReadError(code: "not_repository").detail == "Kit can only show diffs inside a git repository.")
        #expect(DiffReadError(code: "capacity_exceeded").errorDescription == "The workspace is busy")
        #expect(DiffReadError(code: "capacity_exceeded").detail == nil)
        struct Code: RawRepresentable { let rawValue: String }
        struct Problem { let code: Code }
        struct Payload { let error: Problem }
        enum Output { case notFound(Payload) }
        #expect(DiffReadError.code(in: Output.notFound(Payload(error: Problem(code: Code(rawValue: "not_repository"))))) == "not_repository")
        #expect(DiffReadError.code(in: "no code here") == "unavailable")
    }

    /// A catalog entry for the target toggle tests.
    static func targetJSON(_ id: String, _ kind: String, base: String?, head: String?, label: String,
                           ref: String? = nil, baseRef: String? = nil, subject: String? = nil) -> String {
        let baseJSON = base.map { #"{"kind":"commit","oid":"\#($0)"}"# } ?? #"{"kind":"empty_tree"}"#
        let headJSON = head.map { #"{"kind":"commit","oid":"\#($0)"}"# } ?? #"{"kind":"working_tree"}"#
        var metadata = [#""label":"\#(label)""#]
        if let ref { metadata.append(#""refName":"\#(ref)""#) }
        if let baseRef { metadata.append(#""baseRefName":"\#(baseRef)""#) }
        if let subject, let head { metadata += [#""subject":"\#(subject)""#, #""abbreviatedOid":"\#(head)""#] }
        return #"{"reference":"ref_\#(id)","targetId":"\#(id)","kind":"\#(kind)","base":\#(baseJSON),"head":\#(headJSON),"metadata":{\#(metadata.joined(separator: ","))}}"#
    }

    static func catalogJSON(_ entries: [String]) -> String {
        #"{"sessionId":"session_test","workspaceId":"workspace_test","targets":[\#(entries.joined(separator: ","))],"diagnostics":[]}"#
    }

    static func targets(_ entries: [String]) throws -> [WireDiffTargetEntry] {
        try #require(try JSONDecoder().decode(WireDiffTargetCatalog.self, from: Data(catalogJSON(entries).utf8)).targets)
    }

    /// The working tree; this branch against its default base, then
    /// another base; and a commit.
    static let workingTree = targetJSON("wt", "working_tree", base: "c3", head: nil, label: "Working tree")
    static let defaultBranch = targetJSON("br_main", "branch", base: "m1", head: "c3", label: "feat vs origin/main",
                                          ref: "feat", baseRef: "origin/main")
    static let otherBranch = targetJSON("br_schema", "branch", base: "s1", head: "c3", label: "feat vs cca-2701-schema",
                                        ref: "feat", baseRef: "cca-2701-schema")
    static let commit = targetJSON("c3", "commit", base: "c2", head: "c3", label: "c3  Retry closed-loop tasks",
                                   subject: "Retry closed-loop tasks")

    @MainActor @Test func targetToggleOffersTheWorkingTreeAndTheDefaultBranch() throws {
        let targets = try Self.targets([Self.workingTree, Self.defaultBranch, Self.otherBranch, Self.commit])
        let branch = DiffTargetChoices.branch(in: targets)
        #expect(DiffTargetChoices.workingTree(in: targets)?.targetId == "wt")
        #expect(branch?.targetId == "br_main")
        #expect(DiffTargetChoices.comparison(try #require(branch)) == "feat vs origin/main")
        #expect(DiffTargetChoices.selection(nil, observed: false, branch: branch) == .workingTree)
        #expect(DiffTargetChoices.selection(targets[0], observed: true, branch: branch) == .workingTree)
        #expect(DiffTargetChoices.selection(targets[1], observed: true, branch: branch) == .branch)
        // Targets the toggle doesn't name, as a note's chip opens them, select neither; the label names them.
        #expect(DiffTargetChoices.selection(targets[2], observed: true, branch: branch) == .other)
        #expect(DiffTargetChoices.comparison(targets[2]) == "feat vs cca-2701-schema")
        #expect(DiffTargetChoices.selection(targets[3], observed: true, branch: branch) == .other)
        #expect(DiffTargetChoices.comparison(targets[3]) == "c3 Retry closed-loop tasks")
        #expect(DiffTargetChoices.selection(nil, observed: true, branch: branch) == .other)
    }

    @MainActor @Test func targetToggleHasNoBranchWhenDetached() throws {
        let targets = try Self.targets([Self.workingTree, Self.commit])
        #expect(DiffTargetChoices.branch(in: targets) == nil)
        #expect(DiffTargetChoices.selection(targets[0], observed: true, branch: nil) == .workingTree)
        #expect(DiffTargetChoices.selection(targets[1], observed: true, branch: nil) == .other)
    }

    @MainActor @Test func chipOpensATargetTheToggleDoesNotName() async throws {
        let client = DiffTestClient(), model = DiffState()
        model.catalog = try JSONDecoder().decode(WireDiffTargetCatalog.self, from: Data(Self.catalogJSON([
            Self.workingTree, Self.defaultBranch,
            Self.targetJSON("difftarget_test", "branch", base: "s1", head: "c3", label: "feat vs cca-2701-schema", ref: "feat", baseRef: "cca-2701-schema"),
        ]).utf8))
        let targets = try #require(model.catalog?.targets)
        let document = try DiffTestData.document()
        let note = try FileAnnotation(id: 7, anchor: #require(document.anchor(rows: 1...1, side: "old")), body: "Keep this", source: "old source", stale: false, complete: true)
        #expect(await model.openAnnotation(note, client: client, session: "session_test"))
        #expect(await client.reads.last?.targetId == "difftarget_test")
        #expect(await client.catalogLists == 0)
        #expect(model.target?.targetId == "difftarget_test")
        #expect(DiffTargetChoices.selection(model.target, observed: model.observation != nil,
                                            branch: DiffTargetChoices.branch(in: targets)) == .other)
    }

    @MainActor @Test func chipOpeningBeforeTheCatalogKeepsItsTargetWhilePolling() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setCatalog(Self.catalogJSON([Self.workingTree,
            Self.targetJSON("difftarget_test", "commit", base: "c2", head: "c3", label: "c3  Retry", subject: "Retry")]))
        let document = try DiffTestData.document()
        let note = try FileAnnotation(id: 7, anchor: #require(document.anchor(rows: 1...1, side: "old")), body: "Keep this", source: "old source", stale: false, complete: true)
        #expect(model.catalog == nil)
        #expect(await model.openAnnotation(note, client: client, session: "session_test"))
        #expect(model.target?.targetId == "difftarget_test")
        // The note's commit is pinned, so polling only lists targets.
        await model.poll(client: client, session: "session_test", canApply: { true })
        #expect(await client.observations.isEmpty)
        #expect(await client.catalogLists == 2)
        #expect(model.target?.targetId == "difftarget_test")
        #expect(model.observation?.target.id == "difftarget_test")
        #expect(model.document?.range(note.anchor) == 1...1)
    }

    static let workingTreeFirst = catalogJSON([workingTree, defaultBranch])

    @MainActor @Test func pollingABranchListsTargetsWithoutObservingIt() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setCatalog(Self.workingTreeFirst)
        await model.refresh(client: client, session: "session_test")
        let branch = try #require(model.catalog?.targets?.first { $0.kind == "branch" })
        await model.select(branch, client: client, session: "session_test")
        #expect(await client.observations.map(\.expectedTargetId) == ["wt", "br_main"])
        await model.poll(client: client, session: "session_test", canApply: { true })
        #expect(await client.observations.map(\.expectedTargetId) == ["wt", "br_main"])
        #expect(await client.catalogLists == 2)
        #expect(model.target?.targetId == "br_main")
        #expect(model.files.map(\.path) == ["main.swift"])
    }

    @MainActor @Test func pollingFollowsTheBranchToItsNewCommit() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setCatalog(Self.workingTreeFirst)
        await model.refresh(client: client, session: "session_test")
        await model.select(try #require(model.catalog?.targets?.first { $0.kind == "branch" }), client: client, session: "session_test")
        // A commit on feat moves its head, and so the branch target's identity.
        await client.setCatalog(Self.catalogJSON([
            Self.targetJSON("wt_c4", "working_tree", base: "c4", head: nil, label: "Working tree"),
            Self.targetJSON("br_main_c4", "branch", base: "m1", head: "c4", label: "feat vs origin/main", ref: "feat", baseRef: "origin/main"),
        ]))
        await model.poll(client: client, session: "session_test", canApply: { true })
        #expect(await client.observations.map(\.expectedTargetId) == ["wt", "br_main", "br_main_c4"])
        #expect(model.target?.targetId == "br_main_c4")
        #expect(DiffTargetChoices.selection(model.target, observed: true, branch: DiffTargetChoices.branch(in: model.catalog?.targets ?? [])) == .branch)
    }

    /// A clock a test moves by hand.
    final class TestClock: @unchecked Sendable {
        var instant = ContinuousClock.now
        func advance(_ by: Duration) { instant = instant.advanced(by: by) }
    }

    @MainActor @Test func switchingBackToTheWorkingTreeShowsItAtOnce() async throws {
        let client = DiffTestClient(), model = DiffState(), clock = TestClock()
        model.now = { clock.instant }
        await client.setCatalog(Self.workingTreeFirst)
        await model.refresh(client: client, session: "session_test")
        let tree = try #require(model.target)
        await model.loadFile(try #require(model.files.first), client: client, session: "session_test")
        await model.select(try #require(model.catalog?.targets?.first { $0.kind == "branch" }), client: client, session: "session_test")
        #expect(model.warm?.observation?.target.id == "difftarget_test")
        model.collapsed = ["main.swift"]
        let reads = await client.reads.count
        // Coming back adopts the kept working tree and its loaded file
        // without asking the server.
        await client.setHoldObserve(true)
        await model.select(tree, client: client, session: "session_test", clearingFolds: true)
        #expect(await client.observations.map(\.expectedTargetId) == ["wt", "br_main"])
        #expect(await client.reads.count == reads)
        #expect(model.target?.targetId == "wt")
        #expect(model.pendingTarget == nil && !model.loading)
        #expect(model.files.map(\.path) == ["main.swift"])
        #expect(model.fileStates["main.swift"]?.document?.file.path == "main.swift")
        #expect(model.collapsed.isEmpty)
        #expect(model.warm == nil)
    }

    @MainActor @Test func aKeptWorkingTreeIsAgedFromItsObservation() async throws {
        let client = DiffTestClient(), model = DiffState(), clock = TestClock()
        model.now = { clock.instant }
        await client.setCatalog(Self.workingTreeFirst)
        await model.refresh(client: client, session: "session_test")
        let tree = try #require(model.target)
        // Switching away 8 s after the working tree was observed, and back
        // 4 s later, is 12 s past its observation: too old to show.
        clock.advance(.seconds(8))
        await model.select(try #require(model.catalog?.targets?.first { $0.kind == "branch" }), client: client, session: "session_test")
        clock.advance(.seconds(4))
        await model.select(tree, client: client, session: "session_test")
        #expect(await client.observations.map(\.expectedTargetId) == ["wt", "br_main", "wt"])
        #expect(model.target?.targetId == "wt")
    }

    @MainActor @Test func anUnchangedPollRenewsTheWorkingTreesAge() async throws {
        let client = DiffTestClient(), model = DiffState(), clock = TestClock()
        model.now = { clock.instant }
        await client.setCatalog(Self.workingTreeFirst)
        await model.refresh(client: client, session: "session_test")
        let tree = try #require(model.target)
        // Past the limit since the first observation, a poll finds nothing
        // changed: the shown diff stays, current as of that poll.
        clock.advance(.seconds(11))
        await model.poll(client: client, session: "session_test", canApply: { true })
        #expect(model.observedAt == clock.instant)
        await model.select(try #require(model.catalog?.targets?.first { $0.kind == "branch" }), client: client, session: "session_test")
        await model.select(tree, client: client, session: "session_test")
        #expect(await client.observations.map(\.expectedTargetId) == ["wt", "wt", "br_main"])
        #expect(model.target?.targetId == "wt")
    }

    @MainActor @Test func pollingABranchKeepsTheWorkingTreeReadyWithoutRereadingIt() async throws {
        let client = DiffTestClient(), model = DiffState(), clock = TestClock()
        model.now = { clock.instant }
        await client.setCatalog(Self.workingTreeFirst)
        await model.refresh(client: client, session: "session_test")
        let tree = try #require(model.target)
        await model.select(try #require(model.catalog?.targets?.first { $0.kind == "branch" }), client: client, session: "session_test")
        let reads = await client.reads.count
        clock.advance(.seconds(8))
        await model.poll(client: client, session: "session_test", keepingWorkingTreeReady: true, canApply: { true })
        let kept = try #require(model.warm)
        clock.advance(.seconds(5))
        await model.poll(client: client, session: "session_test", keepingWorkingTreeReady: true, canApply: { true })
        // Each poll observes the working tree, never the branch, and reads no
        // file; an unchanged working tree keeps its kept state.
        #expect(await client.observations.map(\.expectedTargetId) == ["wt", "br_main", "wt", "wt"])
        #expect(await client.reads.count == reads)
        #expect(model.warm === kept)
        #expect(model.target?.targetId == "br_main")
        // 13 s after the first observation, but 0 s after the last poll's.
        await model.select(tree, client: client, session: "session_test")
        #expect(await client.observations.count == 4)
        #expect(model.target?.targetId == "wt")
    }

    @MainActor @Test func aFileStillLoadingWhenSwitchingAwayLoadsAgainOnReturn() async throws {
        let client = DiffTestClient(), model = DiffState(), clock = TestClock()
        model.now = { clock.instant }
        await client.setMultipleFiles()
        await client.setCatalog(Self.workingTreeFirst)
        await model.refresh(client: client, session: "session_test")
        let tree = try #require(model.target)
        let greeting = try #require(model.files.first { $0.path == "greeting.swift" })
        await client.holdReads(of: "greeting.swift")
        let loading = Task { await model.loadFile(greeting, client: client, session: "session_test") }
        try await eventually { await client.reads.contains { $0.path == "greeting.swift" } }
        await model.select(try #require(model.catalog?.targets?.first { $0.kind == "branch" }), client: client, session: "session_test")
        loading.cancel()
        await client.holdReads(of: nil)
        await loading.value
        #expect(model.warm?.fileStates["greeting.swift"] == nil)
        await model.select(tree, client: client, session: "session_test")
        #expect(await client.observations.map(\.expectedTargetId) == ["wt", "br_main"])
        #expect(model.target?.targetId == "wt")
        await model.loadFile(greeting, client: client, session: "session_test")
        #expect(await client.reads.filter { $0.path == "greeting.swift" }.count == 2)
        #expect(model.fileStates["greeting.swift"]?.document?.file.path == "greeting.swift")
    }

    @MainActor @Test func aWorkingTreeOpenedForANoteIsNotKept() async throws {
        let client = DiffTestClient(), model = DiffState()
        model.catalog = try JSONDecoder().decode(WireDiffTargetCatalog.self, from: Data(Self.catalogJSON([
            Self.targetJSON("difftarget_test", "working_tree", base: "c3", head: nil, label: "Working tree"), Self.defaultBranch,
        ]).utf8))
        let document = try DiffTestData.document()
        let note = try FileAnnotation(id: 7, anchor: #require(document.anchor(rows: 1...1, side: "old")), body: "Keep this", source: "old source", stale: false, complete: true)
        #expect(await model.openAnnotation(note, client: client, session: "session_test"))
        let tree = try #require(model.target)
        await model.select(try #require(model.catalog?.targets?.first { $0.kind == "branch" }), client: client, session: "session_test")
        #expect(model.warm == nil)
        await model.select(tree, client: client, session: "session_test")
        #expect(await client.observations.map(\.expectedTargetId) == ["br_main", "difftarget_test"])
    }

    @MainActor @Test func aCommitNoLongerListedStaysShownThroughPollsAndRefreshes() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setCatalog(Self.catalogJSON([Self.workingTree, Self.commit]))
        await model.refresh(client: client, session: "session_test")
        await model.select(try #require(model.catalog?.targets?.first { $0.kind == "commit" }), client: client, session: "session_test")
        // Newer commits push it out of the recent ones the catalog lists.
        await client.setCatalog(Self.catalogJSON([Self.workingTree]))
        await model.poll(client: client, session: "session_test", canApply: { true })
        await model.refresh(client: client, session: "session_test")
        #expect(await client.observations.map(\.expectedTargetId) == ["wt", "c3"])
        #expect(model.target?.targetId == "c3")
        #expect(model.files.map(\.path) == ["main.swift"])
    }

    @MainActor @Test func aSwitchKeepsTheShownDiffUntilItsFilesArrive() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setCatalog(Self.workingTreeFirst)
        await model.refresh(client: client, session: "session_test")
        let branch = try #require(model.catalog?.targets?.first { $0.kind == "branch" })
        model.collapsed = ["main.swift"]
        await client.setHoldObserve(true)
        let switching = Task { await model.select(branch, client: client, session: "session_test", clearingFolds: true) }
        try await eventually { await client.observations.count == 2 }
        #expect(model.pendingTarget?.targetId == "br_main")
        #expect(model.target?.targetId == "wt")
        #expect(model.files.map(\.path) == ["main.swift"])
        #expect(model.collapsed == ["main.swift"])
        await client.setHoldObserve(false)
        await switching.value
        #expect(model.pendingTarget == nil)
        #expect(model.target?.targetId == "br_main")
        #expect(model.collapsed.isEmpty)
        #expect(model.document?.file.path == "main.swift")
    }

    @MainActor @Test func aCancelledSwitchKeepsTheShownDiff() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setCatalog(Self.workingTreeFirst)
        await model.refresh(client: client, session: "session_test")
        let branch = try #require(model.catalog?.targets?.first { $0.kind == "branch" })
        await client.setHoldObserve(true)
        let switching = Task { await model.select(branch, client: client, session: "session_test", clearingFolds: true) }
        try await eventually { await client.observations.count == 2 }
        switching.cancel()
        await switching.value
        #expect(model.pendingTarget == nil)
        #expect(!model.loading)
        #expect(model.target?.targetId == "wt")
        #expect(model.files.map(\.path) == ["main.swift"])
        #expect(model.error == nil)
    }

    @MainActor @Test func pollingKeepsANoteTargetTheCatalogDoesNotList() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setCatalog(Self.catalogJSON([Self.workingTree]))
        let document = try DiffTestData.document()
        let note = try FileAnnotation(id: 7, anchor: #require(document.anchor(rows: 1...1, side: "old")), body: "Keep this", source: "old source", stale: false, complete: true)
        #expect(await model.openAnnotation(note, client: client, session: "session_test"))
        #expect(model.target == nil)
        #expect(DiffTargetChoices.selection(model.target, observed: model.observation != nil, branch: nil) == .other)
        await model.poll(client: client, session: "session_test", canApply: { true })
        #expect(await client.observations.isEmpty)
        #expect(await client.catalogLists == 2)
        #expect(model.observation?.target.id == "difftarget_test")
        #expect(model.document?.range(note.anchor) == 1...1)
    }

    @MainActor @Test func continuationPinsRevisionAndRejectsRepeatedCursor() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setRepeatCursor()
        await model.refresh(client: client, session: "session_test")
        #expect(model.document?.file.path == "main.swift")
        #expect(model.lineCursor == "repeated")
        let file = try #require(model.document?.file)
        await model.read(file, client: client, session: "session_test", more: true)
        #expect(model.stale)
        #expect(model.document?.rows.count == 4)
        let reads = await client.reads
        #expect(reads.last?.cursor == "repeated")
        #expect(reads.last?.targetRevision == "diffrev_test")
        #expect(reads.last?.expectedFileRevision == "diff_file_test")
        let target = try #require(model.target)
        await model.select(target, client: client, session: "session_test", more: true)
        #expect(await client.observations.last?.expectedTargetRevision == "diffrev_test")
        #expect(await client.observations.last?.cursor == "files-next")
    }

    @MainActor @Test func invalidatedReadCannotOverwriteNewWorkspace() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setSlow()
        let task = Task { await model.refresh(client: client, session: "session_test") }
        // Invalidate while the slow read is in flight.
        try await eventually { await !client.reads.isEmpty }
        model.invalidate()
        await task.value
        #expect(model.catalog == nil && model.document == nil)
        #expect(model.loading == false)
    }

    @MainActor @Test func prefetchLoadsFilesInOrderUntilTheBudgetIsSpent() async throws {
        let client = DiffTestClient()
        await client.setTallFiles()
        let model = DiffState()
        model.prefetchFileLimit = 5
        await model.refresh(client: client, session: "session_test")
        await model.prefetch(client: client, session: "session_test")
        let first = (0..<5).map { "Sources/File\($0).swift" }
        #expect(model.fileStates.keys.sorted() == first)
        #expect(model.fileStates.values.allSatisfy { $0.document != nil })
        // The selected file was read once by the target; the rest in list order.
        #expect(await client.reads.map(\.path) == first)
    }

    @MainActor @Test func aFileComingIntoViewLoadsWithTheNextFew() async throws {
        let client = DiffTestClient()
        await client.setTallFiles()
        let model = DiffState()
        await model.refresh(client: client, session: "session_test")
        await model.appeared(model.files[10], client: client, session: "session_test")
        #expect(model.fileStates.keys.sorted() == (10...13).map { "Sources/File\($0).swift" })
    }

    @MainActor @Test func aNewRevisionKeepsUnchangedFilesAndReloadsChangedOnes() async throws {
        let client = DiffTestClient()
        await client.setTallFiles()
        let model = DiffState()
        model.prefetchFileLimit = 5
        await model.refresh(client: client, session: "session_test")
        await model.prefetch(client: client, session: "session_test")
        let before = model.fileStates
        before["Sources/File2.swift"]?.measuredHeights["laid out"] = 704
        await client.change("Sources/File3.swift")
        await model.poll(client: client, session: "session_test", canApply: { true })
        #expect(model.observation?.revision == "diffrev_updated")
        let kept = ["Sources/File0.swift", "Sources/File1.swift", "Sources/File2.swift", "Sources/File4.swift"]
        #expect(model.fileStates.keys.sorted() == kept)
        for path in kept {
            #expect(model.fileStates[path] === before[path])
            #expect(model.fileStates[path]?.document?.observation.revision == "diffrev_updated")
            #expect(model.fileStates[path]?.document?.identity == before[path]?.document?.identity)
        }
        #expect(model.fileStates["Sources/File2.swift"]?.measuredHeights["laid out"] == 704)
    }

    @MainActor @Test func pollingPreservesExpandedPagesAndDefersDuringEditing() async throws {
        let client = DiffTestClient(), model = DiffState()
        await model.refresh(client: client, session: "session_test")
        await model.select(try #require(model.target), client: client, session: "session_test", more: true)
        #expect(model.fileCursor == nil)
        await model.poll(client: client, session: "session_test", canApply: { true })
        #expect(model.fileCursor == nil)
        #expect(model.document?.rows.count == 4)
        await client.advanceRevision()
        await model.poll(client: client, session: "session_test", canApply: { true })
        #expect(model.document?.observation.revision == "diffrev_updated")
        #expect(model.fileCursor == "files-next")
        let reads = await client.reads.count
        await model.poll(client: client, session: "session_test", canApply: { false })
        #expect(await client.reads.count == reads)
        await client.setSlow()
        var canApply = true
        let task = Task { await model.poll(client: client, session: "session_test", canApply: { canApply }) }
        try await eventually { await client.reads.count > reads }
        canApply = false
        model.error = "Draft started"
        await task.value
        #expect(model.error == "Draft started")
    }

    @Test func splitRowsPairReplacementsAndKeepSideSpecificAnchors() throws {
        let document = try DiffTestData.document(), pair = document.split()
        #expect(pair.old.rows.map(\.kind) == ["context", "deletion", "context"])
        #expect(pair.new.rows.map(\.kind) == ["context", "addition", "context"])
        #expect(pair.old.rows.map(\.oldLine) == [1, 2, 3])
        #expect(pair.new.rows.map(\.newLine) == [1, 2, 3])
        let old = try #require(pair.old.anchor(rows: 0...1, side: "old"))
        let new = try #require(pair.new.anchor(rows: 1...2, side: "new"))
        #expect(old.workingTreeDiff?.startLine == 1 && old.workingTreeDiff?.endLine == 2)
        #expect(new.workingTreeDiff?.startLine == 2 && new.workingTreeDiff?.endLine == 3)
        #expect(pair.new.range(old) == nil && pair.old.range(new) == nil)
        #expect(pair.old.range(old) == 0...1 && pair.new.range(new) == 1...2)
        let addedOnly = DiffTestData.hunk.replacingOccurrences(of: #"{"kind":"deletion","oldLine":2,"content":"    print(\"Hello\")","hasTerminatingLF":true},"#, with: "")
        let hunk = try JSONDecoder().decode(WireDiffHunk.self, from: Data(addedOnly.utf8))
        let uneven = DiffDocument(observation: document.observation, file: document.file, hunks: [hunk]).split()
        #expect(uneven.old.rows[1].kind == "placeholder")
        #expect(uneven.old.rows[1].oldLine == nil)
        #expect(uneven.new.rows[1].newLine == 2)
        #expect(uneven.old.rows.count == uneven.new.rows.count)
    }

    @MainActor @Test func continuousFilesRetainIndependentDocumentsAndReveal() async throws {
        let client = DiffTestClient(), model = DiffState()
        await client.setMultipleFiles()
        await model.refresh(client: client, session: "session_test")
        for file in model.files { await model.loadFile(file, client: client, session: "session_test") }
        let second = try #require(model.fileStates["greeting.swift"]?.document)
        #expect(model.fileStates["main.swift"]?.document?.file.path == "main.swift")
        let note = try FileAnnotation(id: 7, anchor: #require(second.anchor(rows: 2...2, side: "new")), body: "Greeting", source: "source", stale: false, complete: true)
        #expect(await model.openAnnotation(note, client: client, session: "session_test"))
        #expect(model.files.map(\.path) == ["main.swift", "greeting.swift"])
        #expect(model.fileStates["main.swift"]?.document?.file.path == "main.swift")
        #expect(model.fileStates["greeting.swift"]?.document?.range(note.anchor) == 2...2)
        model.invalidate()
        #expect(model.fileStates.isEmpty)
    }

    @MainActor @Test func chipRevealUsesAnnotationAuthority() async throws {
        let client = DiffTestClient(), model = DiffState()
        let document = try DiffTestData.document()
        let note = try FileAnnotation(id: 7, anchor: #require(document.anchor(rows: 1...1, side: "old")), body: "Keep this", source: "old source", stale: false, complete: true)
        #expect(await model.openAnnotation(note, client: client, session: "session_test"))
        #expect(await client.reads.last?.annotationId == 7)
        #expect(model.document?.range(note.anchor) == 1...1)
    }
}

extension InlineAnnotationEditorTests {
    @Test func nativeDiffGutterCreatesSidePinnedRangeAndRendersInlineNote() async throws {
        _ = NSApplication.shared
        let document = try DiffTestData.document()
        for dark in [false, true] {
            let annotations = AnnotationState()
            let old = try #require(document.anchor(rows: 1...1, side: "old"))
            let note = try FileAnnotation(id: 1, anchor: old, body: "Keep the original greeting available.", source: "    print(\"Hello\")", stale: false, complete: true)
            annotations.observe([note])
            let host = NSHostingView(rootView: DiffHarness(document: document, annotations: annotations)
                .environment(\.mica, MicaTheme(dark: dark)).environment(\.colorScheme, dark ? .dark : .light))
            let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 860, height: 460), styleMask: [.titled, .closable])
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            // The diff lays out with its rows and the note's block.
            try await eventually {
                guard let controller = InlineAnnotationEditorTests.controller(in: host),
                      let gutter = controller.view.subviews.compactMap({ $0 as? AnnotationGutterOverlay }).first else { return false }
                return gutter.diffRows != nil && controller.textView.layoutManager.blockHeights[1, default: 0] > 40
            }
            let controller = try #require(InlineAnnotationEditorTests.controller(in: host))
            let gutter = try #require(controller.view.subviews.compactMap { $0 as? AnnotationGutterOverlay }.first)
            let manager = controller.textView.layoutManager!
            #expect(controller.textView.string == document.content)
            #expect(manager.edgeInsets.left == 76)
            #expect(gutter.railWidth == 76)
            #expect(manager.blockHeights[1, default: 0] > 40)
            #expect(gutter.diffRows?.map(\.newLine) == [1, nil, 2, 3])
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "/tmp/kit-native-diff-\(dark ? "dark" : "light").png"))
            func event(_ type: NSEvent.EventType, row: Int, x: CGFloat = 40) throws -> NSEvent {
                let line = try #require(manager.lineStorage.getLine(atIndex: row))
                let point = gutter.convert(NSPoint(x: x, y: line.yPos + 5), to: nil)
                return try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            let button = try #require(gutter.buttonRect(for: 0))
            #expect(button.maxX == gutter.railWidth)
            gutter.mouseMoved(with: try event(.mouseMoved, row: 0, x: button.midX))
            #expect(NSCursor.current == NSCursor.pointingHand)
            let down = try event(.leftMouseDown, row: 0)
            #expect(host.hitTest(host.superview!.convert(down.locationInWindow, from: nil)) === gutter)
            gutter.mouseDown(with: down)
            gutter.mouseDragged(with: try event(.leftMouseDragged, row: 1))
            gutter.mouseUp(with: try event(.leftMouseUp, row: 1))
            let anchor = try #require(annotations.editor?.anchor.workingTreeDiff)
            #expect(anchor.side == "old" && anchor.startLine == 1 && anchor.endLine == 2)
            #expect(anchor.targetId == "difftarget_test" && anchor.targetRevision == "diffrev_test")
            _ = try await Self.waitForFocusedInput(in: host, window: window)
            #expect(manager.blockHeights[1, default: 0] > 100)
        }
    }

    @Test func diffRowTintsSitBeneathTheCodeUnderOpaqueThemeColours() async throws {
        // Regression: Flexoki's opaque diffAddedBg/diffRemovedBg once covered the code.
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let json = try String(contentsOf: root.appendingPathComponent("Fixtures/Themes/flexoki.json"), encoding: .utf8)
        let theme = MicaTheme(dark: true, palette: "custom", customJSON: json)
        let host = NSHostingView(rootView: DiffHarness(document: try DiffTestData.document(), annotations: AnnotationState())
            .environment(\.mica, theme).environment(\.colorScheme, .dark))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 860, height: 460), styleMask: [.titled, .closable])
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await eventually {
            InlineAnnotationEditorTests.controller(in: host)?.view.subviews
                .compactMap({ $0 as? AnnotationGutterOverlay }).first?.diffRows != nil
        }
        let controller = try #require(InlineAnnotationEditorTests.controller(in: host))
        let manager = controller.textView.layoutManager!
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
        }
        for (row, token) in [(1, "diffRemovedBg"), (2, "diffAddedBg")] {
            let line = try #require(manager.lineStorage.getLine(atIndex: row))
            var point = controller.textView.convert(NSPoint(x: 0, y: line.yPos + line.height / 2), to: host)
            if !host.isFlipped { point.y = host.bounds.height - point.y }
            let y = Int(point.y * scale)
            // The rail's empty left edge shows the row tint as rendered.
            let tint = try #require(bitmap.colorAt(x: Int(4 * scale), y: y)?.usingColorSpace(.sRGB))
            let surface = try #require(bitmap.colorAt(x: Int(4 * scale), y: Int(200 * scale))?.usingColorSpace(.sRGB))
            #expect(distance(tint, surface) > 0.03, "\(token) tints the row")
            let colors = (Int(80 * scale)..<Int(400 * scale)).compactMap { bitmap.colorAt(x: $0, y: y)?.usingColorSpace(.sRGB) }
            // The row keeps its tint past the end of the code…
            let end = try #require(bitmap.colorAt(x: Int(800 * scale), y: y)?.usingColorSpace(.sRGB))
            #expect(distance(end, tint) < 0.02)
            // …and the code's glyphs draw over it.
            #expect(colors.contains { distance($0, tint) > 0.6 })
        }
    }

    @Test func diffPaneShowsServerFileAndTargetInBothAppearances() async throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            let client = DiffTestClient()
            await client.setMultipleFiles()
            let state = SessionStore(fixture: Fixture(sessions: []), client: client, sessionID: "session_test")
            state.ui.workspace.open(.review)
            await state.ui.workspace.diff.refresh(client: client, session: "session_test")
            let host = NSHostingView(rootView: ReviewPane(state: state)
                .background(MicaTheme(dark: dark).surface)
                .environment(\.mica, MicaTheme(dark: dark)).environment(\.colorScheme, dark ? .dark : .light))
            let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 560), styleMask: [.titled, .closable])
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            /// Editors from the top of the pane down; view order isn't screen order.
            func editors(in view: NSView) -> [TextViewController] {
                func found(_ view: NSView) -> [TextViewController] {
                    if let editor = view.nextResponder as? TextViewController { return [editor] }
                    return view.subviews.flatMap { found($0) }
                }
                return found(view).sorted { $0.view.convert($0.view.bounds, to: nil).maxY > $1.view.convert($1.view.bounds, to: nil).maxY }
            }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: eventuallyLimit)
            var rendered: [TextViewController] = []
            while clock.now < deadline {
                host.layoutSubtreeIfNeeded()
                rendered = editors(in: host)
                let ready = rendered.count == 2 && rendered.allSatisfy { editor in
                    guard let gutter = editor.view.subviews.compactMap({ $0 as? AnnotationGutterOverlay }).first else { return false }
                    return gutter.diffRows?.count == 4 && gutter.frame.height > 70 &&
                        abs(editor.view.frame.height - editor.textView.layoutManager.estimatedHeight() - 8) < 2
                }
                if ready { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(state.ui.workspace.diff.target?.metadata.label == "Working tree")
            #expect(state.ui.workspace.diff.selectedPath == "main.swift")
            let controller = try #require(Self.controller(in: host))
            #expect(controller.textView.string.contains("Bonjour 🌿"))
            #expect(state.ui.workspace.diff.fileStates["greeting.swift"]?.document?.file.path == "greeting.swift")
            #expect(rendered.count == 2)
            for editor in rendered {
                #expect(editor.forwardsVerticalScrollToParent)
                let gutter = try #require(editor.view.subviews.compactMap { $0 as? AnnotationGutterOverlay }.first)
                #expect(gutter.frame.height > 70)
                #expect(gutter.bounds.minY < 10)
                #expect(gutter.diffRows?.count == 4)

                #expect(abs(editor.view.frame.height - editor.textView.layoutManager.estimatedHeight() - 8) < 2)
            }

            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "/tmp/kit-diff-pane-\(dark ? "dark" : "light").png"))
            // The outer hosting scroll view can draw with a negative dirty origin.
            // Both file sections must still paint their semantic diff backgrounds.
            for editor in rendered {
                func color(row: Int) throws -> NSColor {
                    let line = try #require(editor.textView.layoutManager.lineStorage.getLine(atIndex: row))
                    let point = host.convert(NSPoint(x: 600, y: line.yPos + 5), from: editor.textView)
                    let y = host.isFlipped ? point.y : host.bounds.height - point.y
                    return try #require(bitmap.colorAt(x: Int(point.x * CGFloat(bitmap.pixelsWide) / host.bounds.width),
                        y: Int(y * CGFloat(bitmap.pixelsHigh) / host.bounds.height))?.usingColorSpace(.deviceRGB))
                }
                let deletion = try color(row: 1), addition = try color(row: 2)
                #expect(deletion.redComponent > deletion.greenComponent)
                #expect(addition.greenComponent > addition.redComponent)
            }
            var second = try #require(rendered.last)
            let closedHeight = second.view.frame.height
            let gutter = try #require(second.view.subviews.compactMap { $0 as? AnnotationGutterOverlay }.first)
            let button = try #require(gutter.buttonRect(for: 2))
            let point = gutter.convert(NSPoint(x: button.midX, y: button.midY), to: nil)
            #expect(host.hitTest(host.superview!.convert(point, from: nil)) === gutter)
            func click(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            gutter.mouseDown(with: try click(.leftMouseDown))
            gutter.mouseUp(with: try click(.leftMouseUp))
            let editorDeadline = clock.now.advanced(by: eventuallyLimit)
            while clock.now < editorDeadline {
                host.layoutSubtreeIfNeeded()
                second = editors(in: host).last ?? second
                if second.view.frame.height > closedHeight + 80,
                   abs(second.view.frame.height - second.textView.layoutManager.estimatedHeight() - 8) < 2,
                   Self.input(in: host) != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(state.annotationState.editor?.anchor.workingTreeDiff?.path == "greeting.swift")
            // The comment input opens inside the editor, which grows to hold it.
            #expect(second.view.frame.height > closedHeight + 80)
            #expect(abs(second.view.frame.height - second.textView.layoutManager.estimatedHeight() - 8) < 2)
            #expect(Self.input(in: host) != nil)
            state.annotationState.cancelEditor()
            window.setContentSize(NSSize(width: 900, height: 280))
            let outer = try #require(controller.scrollView.enclosingScrollView)
            outer.contentView.scroll(to: .zero)
            let cgEvent = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -100, wheel2: 0, wheel3: 0))
            let wheel = try #require(NSEvent(cgEvent: cgEvent))
            // A wheel over the editor scrolls the pane once the pane has laid
            // out for the shorter window, so keep scrolling until it does.
            try await eventually {
                host.layoutSubtreeIfNeeded()
                controller.scrollView.scrollWheel(with: wheel)
                return outer.contentView.bounds.minY > 0
            }
            #expect(outer.contentView.bounds.minY > 0)
        }
    }

    /// Regression: each editor used to carry a find panel in a hosting view that
    /// tracked safe areas. A screenful of editors under pinned file headers
    /// looped AppKit's constraint passes until it threw.
    @Test func manyTallFilesLoadAndScroll() async throws {
        _ = NSApplication.shared
        let client = DiffTestClient()
        await client.setTallFiles()
        let state = SessionStore(fixture: Fixture(sessions: []), client: client, sessionID: "session_test")
        state.ui.workspace.open(.review)
        let theme = MicaTheme(dark: true)
        let host = NSHostingView(rootView: ReviewPane(state: state).background(theme.surface)
            .environment(\.mica, theme).environment(\.colorScheme, .dark))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled, .closable])
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
        }
        let model = state.ui.workspace.diff
        try await eventually {
            model.fileStates.count == 20 && model.fileStates.values.allSatisfy { $0.document != nil }
        }
        #expect(model.files.count == 20)
        // Every file loads in the background before it is scrolled to.
        #expect(model.fileStates.count == 20)
        #expect(model.fileStates.values.allSatisfy { $0.document != nil })
        let outer = try #require(scrollViews(host).first)
        for step in 0..<20 {
            outer.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 150))
            outer.reflectScrolledClipView(outer.contentView)
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(outer.contentView.bounds.minY > 2000)
        // Files arrive at their size: each laid-out height matches the
        // estimate from its rows that sized it before it was laid out.
        let measured = model.fileStates.values.compactMap { reader in
            reader.document.flatMap { document in reader.measuredHeights.first.map { (document.rows.count, $0.value) } }
        }
        #expect(measured.count >= 5)
        for (rows, height) in measured {
            #expect(DiffState.estimatedHeight(rows: rows) == height)
        }
    }

    @Test func splitAndWrappedDiffsAlignRowsAndPreserveDraftAcrossModes() async throws {
        for dark in [false, true] {
            let client = DiffTestClient()
            await client.setLongLines()
            let state = SessionStore(fixture: Fixture(sessions: []), client: client, sessionID: "session_test")
            // Switching modes changes the app's diff preferences, so this
            // workspace keeps its own.
            let defaults = TestDefaults.make()
            state.ui.workspace = WorkspaceState(demo: false, diffPreferences: DiffPreferences(defaults: defaults))
            state.ui.workspace.open(.review)
            let model = state.ui.workspace.diff
            await model.refresh(client: client, session: "session_test")
            let host = NSHostingView(rootView: ReviewPane(state: state).background(MicaTheme(dark: dark).surface)
                .environment(\.mica, MicaTheme(dark: dark)).environment(\.colorScheme, dark ? .dark : .light))
            let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 1000, height: 650), styleMask: [.titled, .closable])
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            func editors(in view: NSView) -> [TextViewController] {
                if let editor = view.nextResponder as? TextViewController { return [editor] }
                return view.subviews.flatMap { editors(in: $0) }
            }
            try await eventually {
                Self.controller(in: host)?.textView.layoutManager.lineStorage.getLine(atIndex: 2) != nil
            }
            let unified = try #require(Self.controller(in: host))
            let source = unified.textView.string
            let singleHeight = try #require(unified.textView.layoutManager.lineStorage.getLine(atIndex: 2)).height
            model.wrapLines = true
            try await eventually {
                unified.configuration.appearance.wrapLines
                    && (unified.textView.layoutManager.lineStorage.getLine(atIndex: 2)?.height ?? 0) > singleHeight
            }
            #expect(unified.configuration.appearance.wrapLines)
            #expect(unified.textView.string == source)
            #expect(try #require(unified.textView.layoutManager.lineStorage.getLine(atIndex: 2)).height > singleHeight)
            func aligned(_ old: TextViewController, _ new: TextViewController) -> Bool {
                (0..<3).allSatisfy { index in
                    guard let a = old.textView.layoutManager.lineStorage.getLine(atIndex: index),
                          let b = new.textView.layoutManager.lineStorage.getLine(atIndex: index) else { return false }
                    return abs(a.yPos - b.yPos) < 1 && abs(a.height - b.height) < 1
                }
            }
            model.layout = .split
            try await eventually {
                let split = editors(in: host)
                let sides = split.map { $0.view.subviews.compactMap { $0 as? AnnotationGutterOverlay }.first?.fixedSide }
                return split.count == 2 && sides == ["old", "new"] && aligned(split[0], split[1])
            }
            let split = editors(in: host)
            #expect(split.count == 2)
            let old = try #require(split.first), new = try #require(split.last)
            func gutter(_ editor: TextViewController) throws -> AnnotationGutterOverlay {
                try #require(editor.view.subviews.compactMap { $0 as? AnnotationGutterOverlay }.first)
            }
            #expect(try gutter(old).fixedSide == "old")
            #expect(try gutter(new).fixedSide == "new")
            func assertAligned() throws {
                for index in 0..<3 {
                    let a = try #require(old.textView.layoutManager.lineStorage.getLine(atIndex: index))
                    let b = try #require(new.textView.layoutManager.lineStorage.getLine(atIndex: index))
                    #expect(abs(a.yPos - b.yPos) < 1)
                    #expect(abs(a.height - b.height) < 1)
                }
            }
            try assertAligned()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "/tmp/kit-diff-split-\(dark ? "dark" : "light").png"))
            let oldGutter = try gutter(old), button = try #require(try gutter(old).buttonRect(for: 1))
            let point = oldGutter.convert(NSPoint(x: button.midX, y: button.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { oldGutter.mouseDown(with: event) } else { oldGutter.mouseUp(with: event) }
            }
            state.annotationState.draft = "Keep this comment while changing layout."
            let anchor = try #require(state.annotationState.editor?.anchor.workingTreeDiff)
            #expect(anchor.side == "old" && anchor.startLine == 2)
            try await eventually { old.textView.layoutManager.blockHeights[1, default: 0] > 60 && aligned(old, new) }
            try assertAligned()
            #expect(old.textView.layoutManager.blockHeights[1, default: 0] > 60)
            model.layout = .unified
            model.wrapLines = false
            try await eventually {
                editors(in: host).count == 1 && Self.input(in: host)?.string == state.annotationState.draft
            }
            #expect(editors(in: host).count == 1)
            #expect(state.annotationState.draft == "Keep this comment while changing layout.")
            #expect(state.annotationState.editor?.anchor.workingTreeDiff?.side == "old")
            #expect(Self.input(in: host)?.string == state.annotationState.draft)
        }
    }

    private struct DiffHarness: View {
        let document: DiffDocument
        let annotations: AnnotationState
        @State private var position = SourceEditorState()
        var body: some View {
            AnnotatedFileEditor(diff: document, position: $position, annotations: annotations,
                client: DiffTestClient(), session: "session_test", canAnnotate: true)
        }
    }
}

extension DiffTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KIT_DIFF_LIVE_TEST"] == "1"))
    func disposableRepositoryDiffTargetsAndAnnotations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kit-diff-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) throws {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", directory.path] + args
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try git(["init", "-b", "main"])
        try git(["config", "user.email", "kit-test@example.invalid"])
        try git(["config", "user.name", "Kit Test"])
        let file = directory.appendingPathComponent("main.swift")
        try "let value = 1\n".write(to: file, atomically: true, encoding: .utf8)
        try git(["add", "main.swift"]); try git(["commit", "-m", "Initial"])
        try git(["checkout", "-b", "feature"])
        try "let value = 2\n".write(to: file, atomically: true, encoding: .utf8)
        try git(["commit", "-am", "Change"])
        try "let value = 3\n".write(to: file, atomically: true, encoding: .utf8)
        let client = try await HTTPClient.local()
        let model = try #require(try await client.models().first)
        let id = "session_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        _ = try await client.createSession(.init(id: id, cwd: directory.path, name: "Diff verification", model: model.id,
            thinkingLevel: model.thinkingLevels?.first?.rawValue ?? "off", temporary: true))
        do {
            let catalog = try await client.diffTargets(id)
            #expect(Set((catalog.targets ?? []).map(\.kind)) == ["working_tree", "branch", "commit"])
            for kind in ["working_tree", "branch", "commit"] {
                let target = try #require(catalog.targets?.first { $0.kind == kind })
                let page = try await client.observeDiff(id, input: .init(workspaceId: catalog.workspaceId,
                    targetReference: target.reference, expectedTargetId: target.targetId, expectedTargetRevision: nil, pageSize: 100, cursor: nil))
                let changed = try #require(page.files?.first { $0.path == "main.swift" })
                var diff = try await client.readDiff(id, input: .init(targetId: page.observation.target.id,
                    targetRevision: page.observation.revision, path: changed.path, expectedFileRevision: changed.fileRevision,
                    annotationId: nil, pageSize: 1, maxHunks: 1, cursor: nil))
                var hunks = diff.hunks ?? []
                for _ in 0..<10 {
                    guard let cursor = diff.nextCursor, !cursor.isEmpty else { break }
                    diff = try await client.readDiff(id, input: .init(targetId: page.observation.target.id,
                        targetRevision: page.observation.revision, path: changed.path, expectedFileRevision: changed.fileRevision,
                        annotationId: nil, pageSize: 1, maxHunks: 1, cursor: cursor))
                    hunks += diff.hunks ?? []
                }
                #expect(diff.nextCursor == nil || diff.nextCursor == "")
                let document = DiffDocument(observation: diff.observation, file: diff.file, hunks: hunks)
                let row = try #require(document.rows.firstIndex { $0.kind == "addition" })
                let anchor = try #require(document.anchor(rows: row...row, side: "new"))
                let note = try await client.createAnnotation(id, input: .init(anchor: anchor, body: "Review this revision."))
                #expect(note.diffAnchor?.targetRevision == page.observation.revision)
                #expect(note.source == document.rows[row].text)
                #expect(note.diffTarget?.kind == (kind == "working_tree" ? nil : kind))
                try await client.deleteAnnotation(id, id: note.id)
                if kind == "working_tree" {
                    try "let value = 4\n".write(to: file, atomically: true, encoding: .utf8)
                    await #expect(throws: DiffReadError.self) {
                        try await client.readDiff(id, input: .init(targetId: page.observation.target.id,
                            targetRevision: page.observation.revision, path: changed.path, expectedFileRevision: changed.fileRevision,
                            annotationId: nil, pageSize: 500, maxHunks: 10, cursor: nil))
                    }
                }
            }
            try await client.disposeSession(id)
        } catch {
            try? await client.disposeSession(id)
            throw error
        }
    }
}

/// A changed file's path in its Diff header opens the file's tab.
@MainActor
struct DiffFileOpeningTests {
    static func file(_ path: String, change: String, new kind: String) throws -> WireDiffFileSummary {
        let mode = kind == "regular" ? 33188 : 0
        return try JSONDecoder().decode(WireDiffFileSummary.self, from: Data(#"""
            {"path":"\#(path)","change":"\#(change)","old":{"kind":"regular","mode":33188},"new":{"kind":"\#(kind)","mode":\#(mode)},"contentState":"text"}
            """#.utf8))
    }

    @Test func aRegularFileOpensAndItsPathSaysWhatItShows() throws {
        let modified = try Self.file("Sources/main.swift", change: "modified", new: "regular")
        let catalog = try #require(try DiffTestData.catalog().targets?.first)
        let commit = try JSONDecoder().decode(WireDiffTargetEntry.self, from: Data(#"{"reference":"difftargetref_commit.opaque","targetId":"difftarget_commit","kind":"commit","base":{"kind":"commit","oid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"head":{"kind":"commit","oid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},"metadata":{"label":"Change"}}"#.utf8))
        #expect(ReviewPane.openHelp(modified, target: nil) == "Open Sources/main.swift")
        #expect(ReviewPane.openHelp(modified, target: catalog) == "Open Sources/main.swift")
        #expect(ReviewPane.openHelp(modified, target: commit) == "Open Sources/main.swift as it is in the working tree")
        // A deleted file is absent on the new side; a submodule isn't a file.
        #expect(ReviewPane.openHelp(try Self.file("old.swift", change: "deleted", new: "absent"), target: nil) == nil)
        #expect(ReviewPane.openHelp(try Self.file("Vendor/lib", change: "modified", new: "submodule"), target: nil) == nil)
    }

    @Test func aChangedFileOpensBesideTheDiffAndIsSelectedWhereItIs() {
        let workspace = WorkspaceState(demo: false)
        workspace.open(.review)
        let diffTile = workspace.tile(containing: .review)
        workspace.openChangedFile("main.swift")
        // The Diff's tile is alone, so the file gets a tile on its right.
        let fileTile = workspace.tile(containing: .file("main.swift"))
        #expect(workspace.root.tiles == [diffTile, fileTile].compactMap { $0 })
        #expect(workspace.isVisible(.review))
        #expect(workspace.isVisible(.file("main.swift")))
        #expect(workspace.focusedTile == fileTile)
        // Another file joins that tile; an open one is selected where it is.
        workspace.openChangedFile("greeting.swift")
        #expect(workspace.tile(containing: .file("greeting.swift")) == fileTile)
        #expect(workspace.tiles[fileTile!]?.panes == [.file("main.swift"), .file("greeting.swift")])
        workspace.focus(tile: diffTile!)
        workspace.openChangedFile("main.swift")
        #expect(workspace.tiles[fileTile!]?.selected == .file("main.swift"))
        #expect(workspace.panes.filter { $0 == .file("main.swift") }.count == 1)
        #expect(workspace.isVisible(.review))
    }

    @Test func clickingAPathOpensItsFileAndClickingTheRestFolds() async throws {
        _ = NSApplication.shared
        let client = DiffTestClient()
        let state = SessionStore(fixture: Fixture(sessions: []), client: client, sessionID: "session_test")
        state.ui.workspace.open(.review)
        let model = state.ui.workspace.diff
        await model.refresh(client: client, session: "session_test")
        let theme = MicaTheme(dark: true)
        let host = NSHostingView(rootView: ReviewPane(state: state).background(theme.surface)
            .environment(\.mica, theme).environment(\.colorScheme, .dark))
        let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled, .closable])
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await eventually { model.files.map(\.path) == ["main.swift"] }
        host.layoutSubtreeIfNeeded()
        /// Clicks a point in the pane, from its top left, through the window.
        func click(x: CGFloat, y: CGFloat) throws {
            let point = host.convert(NSPoint(x: x, y: y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
        }
        // Under the 30 pt pane header and its rule, the file's 34 pt header
        // starts its path after a 16 pt inset, the caret, and an 8 pt gap.
        try click(x: 50, y: 48)
        try await eventually { state.ui.workspace.panes.contains(.file("main.swift")) }
        #expect(state.ui.workspace.isVisible(.file("main.swift")))
        #expect(state.ui.workspace.isVisible(.review))
        #expect(model.collapsed.isEmpty)
        // The rest of the header folds the file.
        try click(x: 600, y: 48)
        try await eventually { model.collapsed == ["main.swift"] }
        #expect(state.ui.workspace.panes.filter { $0 == .file("main.swift") }.count == 1)
    }
}
