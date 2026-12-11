import Testing
@testable import Kit

/// Comments on a file on the session's server outside its workspace anchor
/// to its absolute path and the revision its download named (ADR 0087).
@MainActor struct HostFileAnnotationTests {
    private static let path = "/var/log/kit/server.log"
    private static let revision = "hostfile_H3T9powiSBvNvpOX7c0rfRXfUK9elSR5ymvVeBfsi7A"

    private static func hostAnchor(path: String = path, revision: String = revision, lines: ClosedRange<Int> = 4...5) -> WireAnnotationAnchor {
        .init(kind: .value2, workspaceFile: nil, workingTreeDiff: nil,
              hostFile: .init(path: path, fileRevision: revision, startLine: lines.lowerBound, endLine: lines.upperBound))
    }

    private static func note(_ anchor: WireAnnotationAnchor, id: UInt64 = 1) throws -> FileAnnotation {
        try FileAnnotation(id: id, anchor: anchor, body: "Why does this repeat?", source: "retry\nretry", stale: false, complete: true)
    }

    @Test func aHostFileCommentNamesItsFileByPathAndOpensItsHostTab() throws {
        let note = try Self.note(Self.hostAnchor())
        #expect(note.isHost && !note.isDiff)
        #expect(note.workspaceID == "")
        #expect(note.label == "server.log:4–5")
        #expect(note.filePane == .hostFile(Self.path))
        #expect(note.anchor.kind == .value2)
        #expect(note.anchor.hostFile == WireHostFileAnnotationAnchor(path: Self.path, fileRevision: Self.revision, startLine: 4, endLine: 5))
        #expect(note.anchor.workspaceFile == nil && note.anchor.workingTreeDiff == nil)

        let workspace = try Self.note(.init(kind: .value0, workspaceFile: .init(workspaceId: "workspace_test", path: "server.log",
            fileRevision: "file_test", startLine: 4, endLine: 5), workingTreeDiff: nil))
        #expect(!workspace.isHost)
        #expect(workspace.filePane == .file("server.log"))
    }

    @Test func aHostFileCommentRefusesAnchorsADownloadWouldNotName() {
        let workspaceFile = WireWorkspaceFileAnnotationAnchor(workspaceId: "workspace_test", path: "server.log",
                                                              fileRevision: "file_test", startLine: 4, endLine: 5)
        let invalid: [(String, WireAnnotationAnchor)] = [
            ("a relative path", Self.hostAnchor(path: "var/log/kit/server.log")),
            ("a home path", Self.hostAnchor(path: "~/server.log")),
            ("an uncleaned path", Self.hostAnchor(path: "/var/log/../kit/server.log")),
            ("a directory's path", Self.hostAnchor(path: "/var/log/")),
            ("a workspace revision", Self.hostAnchor(revision: "file_test")),
            ("a workspace anchor beside it", .init(kind: .value2, workspaceFile: workspaceFile, workingTreeDiff: nil,
                                                   hostFile: Self.hostAnchor().hostFile)),
            ("a workspace file named by absolute path", .init(kind: .value0, workspaceFile: .init(workspaceId: "workspace_test",
                path: Self.path, fileRevision: "file_test", startLine: 4, endLine: 5), workingTreeDiff: nil)),
        ]
        for (name, anchor) in invalid {
            #expect(throws: ClientError.self, "\(name)") { try Self.note(anchor) }
        }
    }

    @Test func aHostFileDocumentPlacesOnlyItsOwnCommentsAndAnchorsNewOnes() throws {
        let document = AnnotationDocument(hostFile: Self.path, revision: Self.revision, content: "one\ntwo\nthree\nretry\nretry\n")
        #expect(document.range(Self.hostAnchor()) == 3...4)
        #expect(document.range(Self.hostAnchor(revision: "hostfile_older")) == nil)
        #expect(document.range(Self.hostAnchor(path: "/var/log/kit/other.log")) == nil)
        #expect(document.range(.init(kind: .value0, workspaceFile: .init(workspaceId: "", path: Self.path,
            fileRevision: Self.revision, startLine: 4, endLine: 5), workingTreeDiff: nil)) == nil)
        let anchor = try #require(document.anchor(1...2, side: nil))
        #expect(anchor.kind == .value2)
        #expect(anchor.hostFile == WireHostFileAnnotationAnchor(path: Self.path, fileRevision: Self.revision, startLine: 2, endLine: 3))

        let state = AnnotationState()
        state.observe([try Self.note(Self.hostAnchor(), id: 1),
                       try Self.note(Self.hostAnchor(revision: "hostfile_older"), id: 2)])
        let preview = MarkdownPreviewAnnotations(document: document, state: state, client: HostAnnotationClient(),
                                                 session: "session_test", canAnnotate: true)
        #expect(preview.notes.map(\.id) == [1])
        preview.begin(2...3)
        #expect(state.editor?.anchor.hostFile == WireHostFileAnnotationAnchor(path: Self.path, fileRevision: Self.revision, startLine: 2, endLine: 3))
    }
}

private struct HostAnnotationClient: AnnotationClient {
    let serverID = "preview"
    let isDemo = true
    func sessions() async throws -> [SessionExcerpt] { [] }
    func snapshot(_ id: String) async throws -> SessionExcerpt { throw ClientError.missingSession }
    func watch(_ id: String, receive: @escaping @Sendable (SessionExcerpt) async -> Void) async throws {}
    func annotations(_ session: String) async throws -> [FileAnnotation] { [] }
    func createAnnotation(_ session: String, input: WireCreateAnnotationInput) async throws -> FileAnnotation { throw ClientError.http(503) }
    func updateAnnotation(_ session: String, input: WireUpdateAnnotationInput) async throws -> FileAnnotation { throw ClientError.http(503) }
    func deleteAnnotation(_ session: String, id: UInt64) async throws {}
}
