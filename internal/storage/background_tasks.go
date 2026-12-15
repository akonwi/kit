package storage

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/akonwi/kit/internal/bgtask"
	"modernc.org/sqlite"
)

const backgroundTaskColumns = `id, session_id, task_key, command, cwd, timeout_ms, status, exit_code, signal,
       cancelled_by, error_message, log_path, delivered, started_at, completed_at`

const backgroundTaskSelect = `SELECT ` + backgroundTaskColumns + ` FROM background_tasks`

// InsertBackgroundTask stores a starting background task.
func (s *Store) InsertBackgroundTask(ctx context.Context, task bgtask.Task) error {
	if s == nil || s.db == nil {
		return fmt.Errorf("store is closed")
	}
	if task.Status != bgtask.StatusStarting || task.ID == "" || task.SessionID == "" {
		return fmt.Errorf("%w: a new task must be starting and identified", bgtask.ErrInvalid)
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("insert background task: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	var existing string
	err = tx.QueryRowContext(ctx, `
		SELECT id FROM background_tasks
		WHERE session_id = ? AND task_key = ? AND status IN (?, ?)`,
		task.SessionID, task.Key, bgtask.StatusStarting, bgtask.StatusRunning).Scan(&existing)
	switch {
	case err == nil:
		return fmt.Errorf("%w: %q", bgtask.ErrKeyInUse, task.Key)
	case !errors.Is(err, sql.ErrNoRows):
		return fmt.Errorf("insert background task: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO background_tasks(
			id, session_id, task_key, command, cwd, timeout_ms, status, log_path, started_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		task.ID, task.SessionID, task.Key, task.Command, task.CWD, task.Timeout.Milliseconds(),
		task.Status, task.LogPath, formatTimestamp(task.StartedAt)); err != nil {
		// A concurrent insert can pass the check above; the indexes decide.
		switch constraintCode(err) {
		case sqliteConstraintUnique:
			return fmt.Errorf("%w: %q", bgtask.ErrKeyInUse, task.Key)
		case sqliteConstraintPrimaryKey:
			return fmt.Errorf("%w: task %s exists", bgtask.ErrConflict, task.ID)
		}
		return fmt.Errorf("insert background task: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("insert background task: %w", err)
	}
	return nil
}

// MarkBackgroundTaskRunning moves a starting task to running.
func (s *Store) MarkBackgroundTaskRunning(ctx context.Context, id string) error {
	return s.updateTask(ctx, "mark background task running", `
		UPDATE background_tasks SET status = ? WHERE id = ? AND status = ?`,
		bgtask.StatusRunning, id, bgtask.StatusStarting)
}

// SettleBackgroundTask stores a task's terminal state while it is unsettled.
func (s *Store) SettleBackgroundTask(ctx context.Context, settled bgtask.Task) (bool, error) {
	if s == nil || s.db == nil {
		return false, fmt.Errorf("store is closed")
	}
	if !settled.Status.Settled() || settled.CompletedAt == nil {
		return false, fmt.Errorf("%w: a settled task needs a terminal status and completion time", bgtask.ErrInvalid)
	}
	result, err := s.db.ExecContext(ctx, `
		UPDATE background_tasks
		SET status = ?, exit_code = ?, signal = ?, cancelled_by = ?, error_message = ?,
		    delivered = ?, completed_at = ?
		WHERE id = ? AND status IN (?, ?)`,
		settled.Status, nullableInt(settled.ExitCode), settled.Signal, settled.CancelledBy, settled.ErrorMessage,
		boolToInt(settled.Delivered), formatTimestamp(*settled.CompletedAt),
		settled.ID, bgtask.StatusStarting, bgtask.StatusRunning)
	if err != nil {
		return false, fmt.Errorf("settle background task: %w", err)
	}
	rows, err := result.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("settle background task: %w", err)
	}
	return rows == 1, nil
}

// MarkBackgroundTaskDelivered records that a task's outcome reached its session.
func (s *Store) MarkBackgroundTaskDelivered(ctx context.Context, id string) error {
	return s.updateTask(ctx, "mark background task delivered", `
		UPDATE background_tasks SET delivered = 1 WHERE id = ?`, id)
}

// BindBackgroundTaskCancelCall records callID as a tool call that cancels
// task id, unless the call already cancels a task of the session, and
// returns the task the call cancels.
func (s *Store) BindBackgroundTaskCancelCall(ctx context.Context, id, callID string) (bgtask.Task, error) {
	if s == nil || s.db == nil {
		return bgtask.Task{}, fmt.Errorf("store is closed")
	}
	if callID == "" {
		return bgtask.Task{}, fmt.Errorf("%w: a cancel call needs an id", bgtask.ErrInvalid)
	}
	task, err := s.GetBackgroundTask(ctx, id)
	if err != nil {
		return bgtask.Task{}, err
	}
	// The first binding of a call wins; a repeat of it binds nothing.
	if _, err := s.db.ExecContext(ctx, `
		INSERT INTO background_task_cancel_calls(session_id, call_id, task_id) VALUES (?, ?, ?)
		ON CONFLICT(session_id, call_id) DO NOTHING`, task.SessionID, callID, id); err != nil {
		return bgtask.Task{}, fmt.Errorf("record background task cancellation: %w", err)
	}
	return s.BackgroundTaskByCancelCall(ctx, task.SessionID, callID)
}

// BackgroundTaskCancelCalls returns the tool calls that cancel task id.
func (s *Store) BackgroundTaskCancelCalls(ctx context.Context, id string) ([]string, error) {
	if s == nil || s.db == nil {
		return nil, fmt.Errorf("store is closed")
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT call_id FROM background_task_cancel_calls WHERE task_id = ? ORDER BY call_id`, id)
	if err != nil {
		return nil, fmt.Errorf("query background task cancellations: %w", err)
	}
	defer rows.Close()
	var calls []string
	for rows.Next() {
		var call string
		if err := rows.Scan(&call); err != nil {
			return nil, fmt.Errorf("decode background task cancellation: %w", err)
		}
		calls = append(calls, call)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("query background task cancellations: %w", err)
	}
	return calls, nil
}

// SQLite's extended result codes for the constraint violations task writes
// map to task errors.
const (
	sqliteConstraintPrimaryKey = 1555
	sqliteConstraintUnique     = 2067
)

// constraintCode returns err's SQLite extended result code, or 0.
func constraintCode(err error) int {
	var sqliteErr *sqlite.Error
	if errors.As(err, &sqliteErr) {
		return sqliteErr.Code()
	}
	return 0
}

func (s *Store) updateTask(ctx context.Context, operation, statement string, arguments ...any) error {
	if s == nil || s.db == nil {
		return fmt.Errorf("store is closed")
	}
	result, err := s.db.ExecContext(ctx, statement, arguments...)
	if err != nil {
		return fmt.Errorf("%s: %w", operation, err)
	}
	rows, err := result.RowsAffected()
	if err != nil {
		return fmt.Errorf("%s: %w", operation, err)
	}
	if rows == 0 {
		return fmt.Errorf("%s: %w", operation, bgtask.ErrNotFound)
	}
	return nil
}

// GetBackgroundTask returns a background task by ID.
func (s *Store) GetBackgroundTask(ctx context.Context, id string) (bgtask.Task, error) {
	return s.oneTask(ctx, backgroundTaskSelect+` WHERE id = ?`, id)
}

// BackgroundTaskByCancelCall returns the session's task a tool call cancelled.
func (s *Store) BackgroundTaskByCancelCall(ctx context.Context, sessionID, callID string) (bgtask.Task, error) {
	if callID == "" {
		return bgtask.Task{}, bgtask.ErrNotFound
	}
	return s.oneTask(ctx, backgroundTaskSelect+`
		WHERE id = (SELECT task_id FROM background_task_cancel_calls WHERE session_id = ? AND call_id = ?)`, sessionID, callID)
}

// LatestBackgroundTaskByKey returns the session's most recently started task under key.
func (s *Store) LatestBackgroundTaskByKey(ctx context.Context, sessionID, key string) (bgtask.Task, error) {
	return s.oneTask(ctx, backgroundTaskSelect+`
		WHERE session_id = ? AND task_key = ? ORDER BY started_at DESC, id DESC LIMIT 1`, sessionID, key)
}

// UndeliveredBackgroundTasks returns a session's settled tasks whose outcomes aren't
// delivered, oldest first.
func (s *Store) UndeliveredBackgroundTasks(ctx context.Context, sessionID string) ([]bgtask.Task, error) {
	return s.queryTasks(ctx, backgroundTaskSelect+`
		WHERE session_id = ? AND delivered = 0 AND status NOT IN (?, ?)
		ORDER BY completed_at, id`, sessionID, bgtask.StatusStarting, bgtask.StatusRunning)
}

// InterruptUnsettledBackgroundTasks settles every unsettled task as interrupted.
func (s *Store) InterruptUnsettledBackgroundTasks(ctx context.Context, message string, at time.Time) ([]bgtask.Task, error) {
	if s == nil || s.db == nil {
		return nil, fmt.Errorf("store is closed")
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, fmt.Errorf("interrupt background tasks: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	if _, err := tx.ExecContext(ctx, `
		UPDATE background_tasks SET status = ?, error_message = ?, completed_at = ?
		WHERE status IN (?, ?)`,
		bgtask.StatusInterrupted, message, formatTimestamp(at), bgtask.StatusStarting, bgtask.StatusRunning); err != nil {
		return nil, fmt.Errorf("interrupt background tasks: %w", err)
	}
	tasks, err := scanTasks(tx.QueryContext(ctx, backgroundTaskSelect+`
		WHERE status = ? AND completed_at = ? AND delivered = 0 ORDER BY started_at, id`,
		bgtask.StatusInterrupted, formatTimestamp(at)))
	if err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, fmt.Errorf("interrupt background tasks: %w", err)
	}
	return tasks, nil
}

// ListBackgroundTasks returns one page of the tasks query matches. The query must be
// normalized.
func (s *Store) ListBackgroundTasks(ctx context.Context, query bgtask.Query) (bgtask.Page, error) {
	var where []string
	var arguments []any
	in := func(column string, values []string) {
		where = append(where, column+` IN (`+strings.TrimSuffix(strings.Repeat("?, ", len(values)), ", ")+`)`)
		for _, value := range values {
			arguments = append(arguments, value)
		}
	}
	if len(query.SessionIDs) > 0 {
		in("session_id", query.SessionIDs)
	}
	if len(query.Keys) > 0 {
		in("task_key", query.Keys)
	}
	if query.KeyPrefix != "" {
		// Keys are ASCII, so a byte prefix is a character prefix; LIKE would
		// ignore case.
		where = append(where, `substr(task_key, 1, ?) = ?`)
		arguments = append(arguments, len(query.KeyPrefix), query.KeyPrefix)
	}
	if query.Text != "" {
		where = append(where, `(instr(lower(task_key), lower(?)) > 0 OR instr(lower(command), lower(?)) > 0)`)
		arguments = append(arguments, query.Text, query.Text)
	}
	switch query.State {
	case bgtask.StateRunning:
		where = append(where, `status IN (?, ?)`)
		arguments = append(arguments, bgtask.StatusStarting, bgtask.StatusRunning)
	case bgtask.StateSettled:
		where = append(where, `status NOT IN (?, ?)`)
		arguments = append(arguments, bgtask.StatusStarting, bgtask.StatusRunning)
	}
	if len(query.Outcomes) > 0 {
		var clauses []string
		for _, outcome := range query.Outcomes {
			switch outcome {
			case bgtask.OutcomeSucceeded:
				clauses = append(clauses, `(status = 'completed' AND signal = '' AND exit_code = 0)`)
			case bgtask.OutcomeFailed:
				clauses = append(clauses, `(status = 'completed' AND NOT (signal = '' AND exit_code IS NOT NULL AND exit_code = 0))`)
			case bgtask.OutcomeTimedOut:
				clauses = append(clauses, `status = 'timed_out'`)
			case bgtask.OutcomeCancelled:
				clauses = append(clauses, `status = 'cancelled'`)
			case bgtask.OutcomeInterrupted:
				clauses = append(clauses, `status = 'interrupted'`)
			}
		}
		where = append(where, `(`+strings.Join(clauses, " OR ")+`)`)
	}
	for _, bound := range []struct {
		column, operator string
		value            *time.Time
	}{
		{"started_at", ">", query.StartedAfter},
		{"started_at", "<", query.StartedBefore},
		{"completed_at", ">", query.SettledAfter},
		{"completed_at", "<", query.SettledBefore},
	} {
		if bound.value != nil {
			where = append(where, bound.column+` IS NOT NULL AND `+bound.column+` `+bound.operator+` ?`)
			arguments = append(arguments, formatTimestamp(*bound.value))
		}
	}
	if query.Delivered != nil {
		where = append(where, `delivered = ?`)
		arguments = append(arguments, boolToInt(*query.Delivered))
	}
	order := `started_at DESC, id DESC`
	if query.Cursor != "" {
		cursor, err := bgtask.DecodeCursor(query.Cursor)
		if err != nil {
			return bgtask.Page{}, err
		}
		operator := "<"
		if query.Order == bgtask.OrderOldest {
			operator = ">"
		}
		where = append(where, `(started_at, id) `+operator+` (?, ?)`)
		arguments = append(arguments, formatTimestamp(cursor.StartedAt), cursor.ID)
	}
	if query.Order == bgtask.OrderOldest {
		order = `started_at, id`
	}
	limit := query.Limit
	if limit <= 0 {
		limit = bgtask.DefaultPageSize
	}
	statement := backgroundTaskSelect
	if len(where) > 0 {
		statement += ` WHERE ` + strings.Join(where, " AND ")
	}
	statement += ` ORDER BY ` + order + ` LIMIT ?`
	// Read one extra row to learn whether another page follows.
	arguments = append(arguments, limit+1)
	tasks, err := s.queryTasks(ctx, statement, arguments...)
	if err != nil {
		return bgtask.Page{}, err
	}
	page := bgtask.Page{Tasks: tasks}
	if len(tasks) > limit {
		page.Tasks = tasks[:limit]
		last := page.Tasks[limit-1]
		page.NextCursor = bgtask.EncodeCursor(bgtask.Cursor{StartedAt: last.StartedAt, ID: last.ID})
	}
	return page, nil
}

func (s *Store) oneTask(ctx context.Context, query string, arguments ...any) (bgtask.Task, error) {
	tasks, err := s.queryTasks(ctx, query, arguments...)
	if err != nil {
		return bgtask.Task{}, err
	}
	if len(tasks) == 0 {
		return bgtask.Task{}, bgtask.ErrNotFound
	}
	return tasks[0], nil
}

func (s *Store) queryTasks(ctx context.Context, query string, arguments ...any) ([]bgtask.Task, error) {
	if s == nil || s.db == nil {
		return nil, fmt.Errorf("store is closed")
	}
	return scanTasks(s.db.QueryContext(ctx, query, arguments...))
}

func scanTasks(rows *sql.Rows, err error) ([]bgtask.Task, error) {
	if err != nil {
		return nil, fmt.Errorf("query background tasks: %w", err)
	}
	defer rows.Close()
	var tasks []bgtask.Task
	for rows.Next() {
		var task bgtask.Task
		var timeoutMillis int64
		var exitCode sql.NullInt64
		var delivered int
		var startedAt string
		var completedAt sql.NullString
		if err := rows.Scan(&task.ID, &task.SessionID, &task.Key, &task.Command, &task.CWD, &timeoutMillis,
			&task.Status, &exitCode, &task.Signal, &task.CancelledBy, &task.ErrorMessage, &task.LogPath,
			&delivered, &startedAt, &completedAt); err != nil {
			return nil, fmt.Errorf("decode background task: %w", err)
		}
		task.Timeout = time.Duration(timeoutMillis) * time.Millisecond
		task.Delivered = delivered != 0
		if exitCode.Valid {
			value := int(exitCode.Int64)
			task.ExitCode = &value
		}
		if task.StartedAt, err = parseTimestamp(startedAt); err != nil {
			return nil, fmt.Errorf("decode background task start time: %w", err)
		}
		if completedAt.Valid {
			completed, err := parseTimestamp(completedAt.String)
			if err != nil {
				return nil, fmt.Errorf("decode background task end time: %w", err)
			}
			task.CompletedAt = &completed
		}
		tasks = append(tasks, task)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("query background tasks: %w", err)
	}
	return tasks, nil
}

func nullableInt(value *int) any {
	if value == nil {
		return nil
	}
	return *value
}

var _ bgtask.Repository = (*Store)(nil)
