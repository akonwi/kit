import KitClient

extension DelimitedTable.Format {
    /// The table format a file tab's path names, or nil for other files.
    init?(pane: WorkspacePane) {
        switch pane {
        case .file(let path), .hostFile(let path), .localFile(let path): self.init(path: path)
        default: return nil
        }
    }

    /// Whether a file tab's header is a table's rather than a text file's.
    /// A CSV or TSV heads as a table from its first read, so the header
    /// doesn't change once the rows arrive; one that won't parse, or that
    /// fails to load, heads as the text it falls back to.
    static func headsTable(_ format: Self?, text: Bool, firstRead: Bool, failure: String?) -> Bool {
        guard format != nil, failure == nil else { return false }
        return text || firstRead
    }
}
