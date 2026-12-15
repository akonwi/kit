-- Background tasks a session's model started with bash (ADR 0091).
CREATE TABLE background_tasks (
    id TEXT PRIMARY KEY,
    session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    task_key TEXT NOT NULL,
    command TEXT NOT NULL,
    cwd TEXT NOT NULL,
    timeout_ms INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL,
    exit_code INTEGER,
    signal TEXT NOT NULL DEFAULT '',
    cancelled_by TEXT NOT NULL DEFAULT '',
    error_message TEXT NOT NULL DEFAULT '',
    log_path TEXT NOT NULL,
    delivered INTEGER NOT NULL DEFAULT 0,
    started_at TEXT NOT NULL,
    completed_at TEXT
);

-- One unsettled task per session and key.
CREATE UNIQUE INDEX background_tasks_active_key_idx
    ON background_tasks(session_id, task_key) WHERE status IN ('starting', 'running');

CREATE INDEX background_tasks_session_started_idx
    ON background_tasks(session_id, started_at, id);

CREATE INDEX background_tasks_started_idx
    ON background_tasks(started_at, id);

-- The tool calls that cancel tasks: each cancels one task of its session,
-- and a task may be the target of several.
CREATE TABLE background_task_cancel_calls (
    session_id TEXT NOT NULL,
    call_id TEXT NOT NULL,
    task_id TEXT NOT NULL REFERENCES background_tasks(id) ON DELETE CASCADE,
    PRIMARY KEY (session_id, call_id)
);

CREATE INDEX background_task_cancel_calls_task_idx
    ON background_task_cancel_calls(task_id);

-- Settled outcomes waiting for delivery, oldest first.
CREATE INDEX background_tasks_undelivered_idx
    ON background_tasks(session_id, completed_at, id)
    WHERE delivered = 0 AND status NOT IN ('starting', 'running');
