-- Annotations may anchor to a file on the server outside the session's
-- workspace (ADR 0087). SQLite can't change a CHECK constraint in place, so
-- the table is rebuilt with every row, column, index, and trigger it had.

CREATE TABLE annotations_next (
    session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    annotation_id INTEGER NOT NULL CHECK(annotation_id > 0),
    anchor_kind TEXT NOT NULL CHECK(anchor_kind IN ('workspace_file', 'working_tree_diff', 'host_file')),
    workspace_id TEXT,
    target_id TEXT,
    target_revision TEXT,
    path TEXT NOT NULL,
    file_revision TEXT NOT NULL,
    side TEXT CHECK(side IN ('old', 'new')),
    start_line INTEGER NOT NULL CHECK(start_line > 0),
    end_line INTEGER NOT NULL CHECK(end_line >= start_line),
    body TEXT NOT NULL,
    preview_start_line INTEGER NOT NULL CHECK(preview_start_line > 0),
    preview_end_line INTEGER NOT NULL CHECK(preview_end_line >= preview_start_line),
    preview_text TEXT NOT NULL,
    preview_truncated INTEGER NOT NULL DEFAULT 0 CHECK(preview_truncated IN (0, 1)),
    submission_id TEXT,
    submitted_at TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    target_workspace_id TEXT,
    target_kind TEXT CHECK(target_kind IN ('commit', 'branch')),
    target_base_kind TEXT CHECK(target_base_kind IN ('empty_tree', 'commit')),
    target_base_oid TEXT,
    target_head_kind TEXT CHECK(target_head_kind = 'commit'),
    target_head_oid TEXT,
    CHECK ((submission_id IS NULL) = (submitted_at IS NULL)),
    CHECK (
        (anchor_kind = 'workspace_file' AND workspace_id IS NOT NULL AND target_id IS NULL AND target_revision IS NULL AND side IS NULL)
        OR
        (anchor_kind = 'working_tree_diff' AND workspace_id IS NULL AND target_id IS NOT NULL AND target_revision IS NOT NULL AND side IS NOT NULL)
        OR
        (anchor_kind = 'host_file' AND workspace_id IS NULL AND target_id IS NULL AND target_revision IS NULL AND side IS NULL)
    ),
    PRIMARY KEY(session_id, annotation_id)
);

INSERT INTO annotations_next(
    session_id, annotation_id, anchor_kind, workspace_id, target_id, target_revision, path, file_revision, side,
    start_line, end_line, body, preview_start_line, preview_end_line, preview_text, preview_truncated,
    submission_id, submitted_at, created_at, updated_at,
    target_workspace_id, target_kind, target_base_kind, target_base_oid, target_head_kind, target_head_oid
)
SELECT
    session_id, annotation_id, anchor_kind, workspace_id, target_id, target_revision, path, file_revision, side,
    start_line, end_line, body, preview_start_line, preview_end_line, preview_text, preview_truncated,
    submission_id, submitted_at, created_at, updated_at,
    target_workspace_id, target_kind, target_base_kind, target_base_oid, target_head_kind, target_head_oid
FROM annotations;

DROP TABLE annotations;

ALTER TABLE annotations_next RENAME TO annotations;

CREATE INDEX annotations_session_order
    ON annotations(session_id, annotation_id);
CREATE INDEX annotations_submission
    ON annotations(session_id, submission_id) WHERE submission_id IS NOT NULL;

CREATE TRIGGER annotations_diff_target_insert
BEFORE INSERT ON annotations
WHEN NOT (
    (NEW.target_workspace_id IS NULL AND NEW.target_kind IS NULL AND NEW.target_base_kind IS NULL AND NEW.target_base_oid IS NULL AND NEW.target_head_kind IS NULL AND NEW.target_head_oid IS NULL)
    OR
    (NEW.anchor_kind = 'working_tree_diff' AND NEW.target_workspace_id IS NOT NULL AND NEW.target_kind IS NOT NULL
     AND NEW.target_base_kind IS NOT NULL AND NEW.target_head_kind = 'commit' AND NEW.target_head_oid IS NOT NULL
     AND ((NEW.target_base_kind = 'empty_tree' AND NEW.target_base_oid IS NULL)
          OR (NEW.target_base_kind = 'commit' AND NEW.target_base_oid IS NOT NULL)))
)
BEGIN
    SELECT RAISE(ABORT, 'invalid annotation diff target');
END;

CREATE TRIGGER annotations_diff_target_update
BEFORE UPDATE OF anchor_kind, target_workspace_id, target_kind, target_base_kind, target_base_oid, target_head_kind, target_head_oid ON annotations
WHEN NOT (
    (NEW.target_workspace_id IS NULL AND NEW.target_kind IS NULL AND NEW.target_base_kind IS NULL AND NEW.target_base_oid IS NULL AND NEW.target_head_kind IS NULL AND NEW.target_head_oid IS NULL)
    OR
    (NEW.anchor_kind = 'working_tree_diff' AND NEW.target_workspace_id IS NOT NULL AND NEW.target_kind IS NOT NULL
     AND NEW.target_base_kind IS NOT NULL AND NEW.target_head_kind = 'commit' AND NEW.target_head_oid IS NOT NULL
     AND ((NEW.target_base_kind = 'empty_tree' AND NEW.target_base_oid IS NULL)
          OR (NEW.target_base_kind = 'commit' AND NEW.target_base_oid IS NOT NULL)))
)
BEGIN
    SELECT RAISE(ABORT, 'invalid annotation diff target');
END;
