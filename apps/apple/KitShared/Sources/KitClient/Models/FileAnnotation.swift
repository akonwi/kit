import Foundation

/// Session-scoped evidence. Summary text must never be used to replace a full body.
///
/// A host file's annotation (ADR 0087) names its file by the cleaned
/// absolute path on the session's server and has no workspace; every other
/// annotation's path is relative to its workspace, so the two never share a
/// path.
public struct FileAnnotation: Codable, Identifiable, Sendable, Equatable {
    public let id: UInt64
    public let workspaceID: String
    public let path: String
    public let revision: String
    public let startLine: Int
    public let endLine: Int
    public let body: String
    public let source: String
    public let stale: Bool
    public let complete: Bool
    public let truncated: Bool
    public let diffAnchor: WireWorkingTreeDiffAnnotationAnchor?
    public let diffTarget: WirePinnedDiffTarget?
    public let validationDeferred: Bool
    public var isDiff: Bool { diffAnchor != nil }
    /// Whether it is on a file on the session's server outside its
    /// workspace, which only a host file annotation names by absolute path.
    public var isHost: Bool { diffAnchor == nil && path.hasPrefix("/") }
    public var statusLabel: String? {
        stale ? (isDiff ? "Diff changed" : "File changed") : validationDeferred ? "Evidence validation pending" : nil
    }
    public var diffContext: String? {
        guard let diffAnchor else { return nil }
        return "\(diffAnchor.side) side · \(diffAnchor.targetId) · \(diffAnchor.targetRevision)"
    }

    public var label: String {
        (path as NSString).lastPathComponent + ":" + rangeLabel
    }
    public var rangeLabel: String { startLine == endLine ? "\(startLine)" : "\(startLine)–\(endLine)" }
    public var anchor: WireAnnotationAnchor {
        if let diffAnchor { return .init(kind: .value1, workspaceFile: nil, workingTreeDiff: diffAnchor) }
        if isHost {
            return .init(kind: .value2, workspaceFile: nil, workingTreeDiff: nil,
                         hostFile: .init(path: path, fileRevision: revision, startLine: startLine, endLine: endLine))
        }
        return .init(kind: .value0, workspaceFile: .init(workspaceId: workspaceID, path: path,
            fileRevision: revision, startLine: startLine, endLine: endLine), workingTreeDiff: nil)
    }

    public init(id: UInt64, anchor: WireAnnotationAnchor, body: String, source: String,
         stale: Bool, complete: Bool, truncated: Bool = false,
         diffTarget: WirePinnedDiffTarget? = nil, validationDeferred: Bool = false) throws {
        let path: String, revision: String, workspaceID: String, start: Int, end: Int
        switch anchor.kind {
        case .value0:
            guard let file = anchor.workspaceFile, anchor.workingTreeDiff == nil, anchor.hostFile == nil, diffTarget == nil,
                  file.workspaceId.hasPrefix("workspace_"), file.fileRevision.hasPrefix("file_") else { throw ClientError.invalidPayload }
            path = file.path; revision = file.fileRevision; workspaceID = file.workspaceId
            start = file.startLine; end = file.endLine
        case .value1:
            guard let diff = anchor.workingTreeDiff, anchor.workspaceFile == nil, anchor.hostFile == nil,
                  diff.targetId.hasPrefix("difftarget_"), diff.targetRevision.hasPrefix("diffrev_"),
                  diff.fileRevision.hasPrefix("diff_file_"), ["old", "new"].contains(diff.side) else { throw ClientError.invalidPayload }
            if let diffTarget {
                func validEndpoint(_ endpoint: WireDiffEndpoint) -> Bool {
                    if endpoint.kind == "empty_tree" { return endpoint.oid == nil || endpoint.oid == "" }
                    guard endpoint.kind == "commit", let oid = endpoint.oid, [40, 64].contains(oid.count) else { return false }
                    return oid.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                }
                guard diffTarget.workspaceId.hasPrefix("workspace_"), ["commit", "branch"].contains(diffTarget.kind),
                      validEndpoint(diffTarget.base), validEndpoint(diffTarget.head), diffTarget.head.kind == "commit",
                      diffTarget.kind != "branch" || diffTarget.base.kind == "commit" else { throw ClientError.invalidPayload }
            }
            path = diff.path; revision = diff.fileRevision; workspaceID = diffTarget?.workspaceId ?? ""
            start = diff.startLine; end = diff.endLine
        case .value2:
            guard let host = anchor.hostFile, anchor.workspaceFile == nil, anchor.workingTreeDiff == nil, diffTarget == nil,
                  HostFilePath.isAnnotatable(host.path), host.fileRevision.hasPrefix("hostfile_") else { throw ClientError.invalidPayload }
            path = host.path; revision = host.fileRevision; workspaceID = ""
            start = host.startLine; end = host.endLine
        }
        let host = anchor.kind == .value2
        guard id > 0, !path.isEmpty, host || !path.hasPrefix("/"), host || !path.split(separator: "/").contains(".."),
              start > 0, end >= start, end - start < 200, !(stale && validationDeferred),
              Self.validBody(body), source.utf8.count <= 16 * 1024 else { throw ClientError.invalidPayload }
        self.id = id; self.workspaceID = workspaceID; self.path = path; self.revision = revision
        startLine = start; endLine = end; self.body = body; self.source = source
        self.stale = stale; self.complete = complete; self.truncated = truncated
        diffAnchor = anchor.workingTreeDiff; self.diffTarget = diffTarget; self.validationDeferred = validationDeferred
    }

    public init(_ value: WireAnnotation, session: String) throws {
        guard value.sessionId == session,
              (value.stale == true) == (value.staleReason != nil),
              value.staleReason?.rawValue != "validation_deferred" else { throw ClientError.invalidPayload }
        try self.init(id: value.id, anchor: value.anchor, body: value.body, source: value.preview.text,
            stale: value.stale == true, complete: true, truncated: value.preview.truncated == true,
            diffTarget: value.diffTarget, validationDeferred: value.validationDeferred == true)
        guard value.preview.startLine == startLine, value.preview.endLine == endLine else { throw ClientError.invalidPayload }
    }

    public init(_ value: WireAnnotationSummary) throws {
        guard value.bodyPreview.utf8.count <= 256, value.preview.utf8.count <= 256,
              (value.stale == true) == (value.staleReason != nil),
              value.staleReason?.rawValue != "validation_deferred" else { throw ClientError.invalidPayload }
        try self.init(id: value.id, anchor: value.anchor, body: value.bodyPreview, source: value.preview,
            stale: value.stale == true, complete: false, diffTarget: value.diffTarget,
            validationDeferred: value.validationDeferred == true)
    }

    public init(_ value: WireSubmittedAnnotation) throws {
        try self.init(id: value.originalAnnotationId, anchor: value.anchor, body: value.body,
            source: value.preview.text, stale: false, complete: true, truncated: value.preview.truncated == true,
            diffTarget: value.diffTarget)
        guard value.preview.startLine == startLine, value.preview.endLine == endLine else { throw ClientError.invalidPayload }
    }

    public static func validBody(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 16 * 1024 &&
        !value.unicodeScalars.contains { scalar in
            scalar != "\n" && scalar != "\t" &&
            (scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format)
        }
    }
}

/// The paths a host file annotation names its file by.
public enum HostFilePath {
    /// Whether `path` is as a host file download reports it: absolute,
    /// cleaned, and free of control and format characters.
    public static func isAnnotatable(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count <= 4096, path != "/", !path.hasSuffix("/") else { return false }
        let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        return !path.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }
    }
}

/// Native selections use UTF-16; protocol ranges are inclusive, one-based LF lines.
public enum AnnotationSelection {
    /// The most lines one annotation covers.
    public static let maximumLines = 200

    public static func lines(in source: String, selection: NSRange) -> ClosedRange<Int>? {
        let units = Array(source.utf16)
        guard selection.location != NSNotFound, selection.location >= 0, selection.length >= 0,
              selection.location <= units.count, selection.length <= units.count - selection.location,
              !units.isEmpty else { return nil }
        let first = units.prefix(selection.location).filter { $0 == 10 }.count + 1
        let lastOffset = selection.length == 0 ? selection.location : selection.location + selection.length - 1
        let last = units.prefix(lastOffset).filter { $0 == 10 }.count + 1
        // The server does not count the empty line after a final newline.
        let count = units.filter { $0 == 10 }.count + (units.last == 10 ? 0 : 1)
        guard first <= count, last <= count, last - first < maximumLines else { return nil }
        return first...last
    }
}
