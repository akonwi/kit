package contract

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/akonwi/kit/internal/identifier"
)

// TaskResultBoundaryKind identifies a background task's outcome in a
// session's conversation (ADR 0091).
const TaskResultBoundaryKind = "task_result"

// DefaultBackgroundTaskPageSize is the page size of a query that doesn't set
// one.
const DefaultBackgroundTaskPageSize = 20

// MaxBackgroundTaskPageSize bounds one page of background tasks.
const MaxBackgroundTaskPageSize = 100

// MaxBackgroundTaskLogChunk bounds the log bytes one read returns.
const MaxBackgroundTaskLogChunk = 64 << 10

// maxBackgroundTaskCommandBytes bounds a task's command, as it bounds a
// direct shell command.
const maxBackgroundTaskCommandBytes = 64 << 10

// BackgroundTaskStatus is a background task's lifecycle state.
type BackgroundTaskStatus string

const (
	// BackgroundTaskRunning is a task whose process runs, or is about to.
	BackgroundTaskRunning BackgroundTaskStatus = "running"
	// BackgroundTaskCompleted is a task whose command exited by itself.
	BackgroundTaskCompleted BackgroundTaskStatus = "completed"
	// BackgroundTaskTimedOut is a task Kit stopped when its timeout passed.
	BackgroundTaskTimedOut BackgroundTaskStatus = "timed_out"
	// BackgroundTaskCancelled is a task the model or a person stopped.
	BackgroundTaskCancelled BackgroundTaskStatus = "cancelled"
	// BackgroundTaskInterrupted is a task the server stopped or lost.
	BackgroundTaskInterrupted BackgroundTaskStatus = "interrupted"
)

// Valid reports whether s is a status the protocol declares.
func (s BackgroundTaskStatus) Valid() bool {
	switch s {
	case BackgroundTaskRunning, BackgroundTaskCompleted, BackgroundTaskTimedOut, BackgroundTaskCancelled, BackgroundTaskInterrupted:
		return true
	}
	return false
}

// BackgroundTaskOutcome is how a settled task ended, for filtering.
type BackgroundTaskOutcome string

const (
	// BackgroundTaskSucceeded is a command that exited with status 0.
	BackgroundTaskSucceeded BackgroundTaskOutcome = "succeeded"
	// BackgroundTaskFailed is a command that exited with another status, or
	// was killed by a signal Kit didn't send.
	BackgroundTaskFailed BackgroundTaskOutcome = "failed"
	// BackgroundTaskOutcomeTimedOut is a task stopped at its timeout.
	BackgroundTaskOutcomeTimedOut BackgroundTaskOutcome = "timed_out"
	// BackgroundTaskOutcomeCancelled is a task the model or a person stopped.
	BackgroundTaskOutcomeCancelled BackgroundTaskOutcome = "cancelled"
	// BackgroundTaskOutcomeInterrupted is a task the server stopped or lost.
	BackgroundTaskOutcomeInterrupted BackgroundTaskOutcome = "interrupted"
)

// Valid reports whether o is an outcome the protocol declares.
func (o BackgroundTaskOutcome) Valid() bool {
	switch o {
	case BackgroundTaskSucceeded, BackgroundTaskFailed, BackgroundTaskOutcomeTimedOut, BackgroundTaskOutcomeCancelled, BackgroundTaskOutcomeInterrupted:
		return true
	}
	return false
}

// BackgroundTaskCancelledBy names who cancelled a task.
type BackgroundTaskCancelledBy string

const (
	// BackgroundTaskCancelledByAgent is the session's model.
	BackgroundTaskCancelledByAgent BackgroundTaskCancelledBy = "agent"
	// BackgroundTaskCancelledByUser is a person, through a client.
	BackgroundTaskCancelledByUser BackgroundTaskCancelledBy = "user"
	// BackgroundTaskCancelledByDeletion is the deletion of the task's session.
	BackgroundTaskCancelledByDeletion BackgroundTaskCancelledBy = "deletion"
)

// Valid reports whether c is a canceller the protocol declares.
func (c BackgroundTaskCancelledBy) Valid() bool {
	switch c {
	case BackgroundTaskCancelledByAgent, BackgroundTaskCancelledByUser, BackgroundTaskCancelledByDeletion:
		return true
	}
	return false
}

// BackgroundTask is one bash command a session's model started in the
// background (ADR 0091). It carries none of the command's output; clients
// read that with the task's log.
type BackgroundTask struct {
	ID        string               `json:"id"`
	SessionID string               `json:"sessionId"`
	Key       string               `json:"key"`
	Command   string               `json:"command"`
	CWD       string               `json:"cwd"`
	Status    BackgroundTaskStatus `json:"status"`
	// Outcome categorizes a settled task.
	Outcome     BackgroundTaskOutcome     `json:"outcome,omitempty"`
	ExitCode    *int                      `json:"exitCode,omitempty"`
	Signal      string                    `json:"signal,omitempty"`
	CancelledBy BackgroundTaskCancelledBy `json:"cancelledBy,omitempty"`
	// TimeoutMS is the task's timeout, when it has one.
	TimeoutMS    int64  `json:"timeoutMs,omitempty"`
	ErrorMessage string `json:"errorMessage,omitempty"`
	LogPath      string `json:"logPath"`
	// Delivered reports that the session's conversation holds the task's
	// outcome, or that none is due.
	Delivered   bool   `json:"delivered,omitempty"`
	StartedAt   string `json:"startedAt"`
	CompletedAt string `json:"completedAt,omitempty"`
}

// Validate checks a task received across a transport boundary.
func (task BackgroundTask) Validate() error {
	if !identifier.Valid(task.ID, "task_") || !identifier.Valid(task.SessionID, "session_") {
		return fmt.Errorf("background task requires task and session ids")
	}
	if !validBackgroundTaskKey(task.Key) {
		return fmt.Errorf("background task key %q is invalid", task.Key)
	}
	if strings.TrimSpace(task.Command) == "" || len(task.Command) > maxBackgroundTaskCommandBytes || !utf8.ValidString(task.Command) || strings.IndexByte(task.Command, 0) >= 0 {
		return fmt.Errorf("background task command is invalid")
	}
	if !validRendererText(task.CWD, 4096) || !validRendererText(task.LogPath, 4096) {
		return fmt.Errorf("background task paths are invalid")
	}
	if !task.Status.Valid() {
		return fmt.Errorf("background task status %q is invalid", task.Status)
	}
	if task.TimeoutMS < 0 || len(task.ErrorMessage) > 4096 || !utf8.ValidString(task.ErrorMessage) || len(task.Signal) > 32 {
		return fmt.Errorf("background task metadata is invalid")
	}
	if err := validateTaskEnding(task.Status, task.ExitCode, task.Signal, task.CancelledBy, task.StartedAt, task.CompletedAt); err != nil {
		return err
	}
	if task.Outcome != expectedTaskOutcome(task.Status, task.ExitCode, task.Signal) {
		return fmt.Errorf("background task outcome %q does not match its status %q", task.Outcome, task.Status)
	}
	return nil
}

// validateTaskEnding checks that how a task ended matches its status: only
// a settled task has an end time, no earlier than its start; a completed
// one, and only it, has an exit code or a signal, not both; and only a
// cancelled one a canceller, which it must have.
func validateTaskEnding(status BackgroundTaskStatus, exitCode *int, signal string, cancelledBy BackgroundTaskCancelledBy, startedAt, completedAt string) error {
	started, err := time.Parse(time.RFC3339Nano, startedAt)
	if err != nil {
		return fmt.Errorf("background task startedAt is invalid")
	}
	settled := status != BackgroundTaskRunning
	if settled != (completedAt != "") {
		return fmt.Errorf("background task completion does not match its status")
	}
	if settled {
		completed, err := time.Parse(time.RFC3339Nano, completedAt)
		if err != nil || completed.Before(started) {
			return fmt.Errorf("background task completedAt is invalid")
		}
	}
	exited := exitCode != nil || signal != ""
	if exited != (status == BackgroundTaskCompleted) || exitCode != nil && signal != "" {
		return fmt.Errorf("background task exit does not match its status")
	}
	if (status == BackgroundTaskCancelled) != (cancelledBy != "") || cancelledBy != "" && !cancelledBy.Valid() {
		return fmt.Errorf("background task canceller does not match its status")
	}
	return nil
}

// expectedTaskOutcome is the listing outcome of a task with status, or ""
// for a running one.
func expectedTaskOutcome(status BackgroundTaskStatus, exitCode *int, signal string) BackgroundTaskOutcome {
	switch status {
	case BackgroundTaskCompleted:
		if signal == "" && exitCode != nil && *exitCode == 0 {
			return BackgroundTaskSucceeded
		}
		return BackgroundTaskFailed
	case BackgroundTaskTimedOut:
		return BackgroundTaskOutcomeTimedOut
	case BackgroundTaskCancelled:
		return BackgroundTaskOutcomeCancelled
	case BackgroundTaskInterrupted:
		return BackgroundTaskOutcomeInterrupted
	}
	return ""
}

func (task BackgroundTask) payloadBytes() int {
	return len(task.ID) + len(task.SessionID) + len(task.Key) + len(task.Command) + len(task.CWD) +
		len(task.ErrorMessage) + len(task.LogPath) + len(task.Signal) + 128
}

// validBackgroundTaskKey reports whether key is 1-64 bytes of ASCII
// letters, digits, '.', '_', ':' or '-'.
func validBackgroundTaskKey(key string) bool {
	if key == "" || len(key) > 64 {
		return false
	}
	for i := 0; i < len(key); i++ {
		c := key[i]
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '.' || c == '_' || c == ':' || c == '-') {
			return false
		}
	}
	return true
}

// BackgroundTaskQuery selects and pages background tasks. Every filter is
// optional, and filters combine with AND. Times are RFC 3339.
type BackgroundTaskQuery struct {
	// SessionIDs limits the listing to these sessions; empty lists every
	// session's tasks.
	SessionIDs []string `json:"sessionIds,omitempty"`
	Keys       []string `json:"keys,omitempty"`
	KeyPrefix  string   `json:"keyPrefix,omitempty"`
	// Query matches a substring of the key or command, ignoring the case of
	// ASCII letters.
	Query         string                  `json:"query,omitempty"`
	State         string                  `json:"state,omitempty"`
	Outcomes      []BackgroundTaskOutcome `json:"outcomes,omitempty"`
	StartedAfter  string                  `json:"startedAfter,omitempty"`
	StartedBefore string                  `json:"startedBefore,omitempty"`
	SettledAfter  string                  `json:"settledAfter,omitempty"`
	SettledBefore string                  `json:"settledBefore,omitempty"`
	// Delivered, when set, matches whether a task's outcome was delivered.
	Delivered *bool `json:"delivered,omitempty"`
	// Order is "newest" (the default) or "oldest", by start time.
	Order  string `json:"order,omitempty"`
	Limit  int    `json:"limit,omitempty"`
	Cursor string `json:"cursor,omitempty"`
}

// Validate checks the query's shape. The server checks it fully.
func (query BackgroundTaskQuery) Validate() error {
	if len(query.SessionIDs) > 100 || len(query.Keys) > 100 || len(query.Outcomes) > 5 {
		return fmt.Errorf("background task query lists too many values")
	}
	for _, id := range query.SessionIDs {
		if !identifier.Valid(id, "session_") {
			return fmt.Errorf("background task query session id %q is invalid", id)
		}
	}
	for _, key := range query.Keys {
		if !validBackgroundTaskKey(key) {
			return fmt.Errorf("background task query key %q is invalid", key)
		}
	}
	if query.KeyPrefix != "" && !validBackgroundTaskKey(query.KeyPrefix) {
		return fmt.Errorf("background task query key prefix is invalid")
	}
	if len(query.Query) > 256 || !utf8.ValidString(query.Query) || strings.IndexByte(query.Query, 0) >= 0 {
		return fmt.Errorf("background task query text is invalid")
	}
	switch query.State {
	case "", "running", "settled":
	default:
		return fmt.Errorf("background task query state %q is invalid", query.State)
	}
	for _, outcome := range query.Outcomes {
		if !outcome.Valid() {
			return fmt.Errorf("background task query outcome %q is invalid", outcome)
		}
	}
	for _, value := range []string{query.StartedAfter, query.StartedBefore, query.SettledAfter, query.SettledBefore} {
		if value == "" {
			continue
		}
		if _, err := time.Parse(time.RFC3339Nano, value); err != nil {
			return fmt.Errorf("background task query time %q is invalid", value)
		}
	}
	switch query.Order {
	case "", "newest", "oldest":
	default:
		return fmt.Errorf("background task query order %q is invalid", query.Order)
	}
	if query.Limit < 0 || query.Limit > MaxBackgroundTaskPageSize || len(query.Cursor) > 512 {
		return fmt.Errorf("background task query page is invalid")
	}
	return nil
}

// BackgroundTaskPage is one page of background tasks.
type BackgroundTaskPage struct {
	Tasks []BackgroundTask `json:"tasks"`
	// NextCursor continues the listing, or is empty on its last page.
	NextCursor string `json:"nextCursor,omitempty"`
}

// Validate checks a page received across a transport boundary.
func (page BackgroundTaskPage) Validate() error {
	if len(page.Tasks) > MaxBackgroundTaskPageSize || len(page.NextCursor) > 512 {
		return fmt.Errorf("background task page is too large")
	}
	for index, task := range page.Tasks {
		if err := task.Validate(); err != nil {
			return fmt.Errorf("background task %d: %w", index, err)
		}
	}
	return nil
}

// BackgroundTaskLog is one chunk of a background task's log.
type BackgroundTaskLog struct {
	// Data is the log's bytes from Offset, base64-encoded. Output need not be
	// UTF-8.
	Data []byte `json:"data"`
	// Offset is the byte offset of Data's first byte.
	Offset int64 `json:"offset"`
	// NextOffset is where the next read starts.
	NextOffset int64 `json:"nextOffset"`
	// Size is the log's size when it was read.
	Size int64 `json:"size"`
	// Settled reports that the task has ended, so the log grows no more.
	Settled bool `json:"settled"`
}

// Validate checks a chunk received across a transport boundary.
func (log BackgroundTaskLog) Validate() error {
	if log.Offset < 0 || len(log.Data) > MaxBackgroundTaskLogChunk || log.NextOffset != log.Offset+int64(len(log.Data)) || log.Size < log.NextOffset {
		return fmt.Errorf("background task log chunk is inconsistent")
	}
	return nil
}

// TaskResultDetails are the details of a task_result boundary.
type TaskResultDetails struct {
	Version     int                       `json:"version"`
	TaskID      string                    `json:"taskId"`
	Key         string                    `json:"key"`
	Command     string                    `json:"command"`
	Status      BackgroundTaskStatus      `json:"status"`
	ExitCode    *int                      `json:"exitCode,omitempty"`
	Signal      string                    `json:"signal,omitempty"`
	CancelledBy BackgroundTaskCancelledBy `json:"cancelledBy,omitempty"`
	StartedAt   string                    `json:"startedAt"`
	CompletedAt string                    `json:"completedAt"`
	LogPath     string                    `json:"logPath"`
}

// Validate checks the details of a task_result boundary from source.
func (details TaskResultDetails) Validate(source string) error {
	if details.Version != 1 || !identifier.Valid(details.TaskID, "task_") || details.Key != source || !validBackgroundTaskKey(details.Key) {
		return fmt.Errorf("task result details require version 1, a task id, and the boundary's key")
	}
	if strings.TrimSpace(details.Command) == "" || !details.Status.Valid() || details.Status == BackgroundTaskRunning {
		return fmt.Errorf("task result details require a command and a settled status")
	}
	return validateTaskEnding(details.Status, details.ExitCode, details.Signal, details.CancelledBy, details.StartedAt, details.CompletedAt)
}

func validateTaskResultDetails(source string, raw json.RawMessage) error {
	var details TaskResultDetails
	if err := json.Unmarshal(raw, &details); err != nil {
		return fmt.Errorf("decode task result details: %w", err)
	}
	return details.Validate(source)
}

// MaxSnapshotBackgroundTasks bounds the background tasks a snapshot lists.
const MaxSnapshotBackgroundTasks = MaxBackgroundTaskPageSize

// validateSnapshotBackgroundTasks checks the tasks a snapshot lists: valid,
// of the snapshot's session, each once, running or undelivered, the running
// ones first.
func validateSnapshotBackgroundTasks(sessionID string, tasks []BackgroundTask) error {
	if len(tasks) > MaxSnapshotBackgroundTasks {
		return fmt.Errorf("snapshot lists more than %d background tasks", MaxSnapshotBackgroundTasks)
	}
	seen := make(map[string]struct{}, len(tasks))
	for index, task := range tasks {
		if index > 0 && task.Status == BackgroundTaskRunning && tasks[index-1].Status != BackgroundTaskRunning {
			return fmt.Errorf("snapshot lists a running background task after a settled one")
		}
		if err := task.Validate(); err != nil {
			return fmt.Errorf("snapshot background task %d: %w", index, err)
		}
		if task.SessionID != sessionID {
			return fmt.Errorf("snapshot background task %d belongs to another session", index)
		}
		if _, duplicate := seen[task.ID]; duplicate {
			return fmt.Errorf("snapshot background task %q is listed twice", task.ID)
		}
		if task.Status != BackgroundTaskRunning && task.Delivered {
			return fmt.Errorf("snapshot background task %q is settled and delivered", task.ID)
		}
		seen[task.ID] = struct{}{}
	}
	return nil
}
