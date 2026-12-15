// Package bgtask owns background tasks: bash commands a session's model
// starts that outlive their tool call (ADR 0091). It defines the task record,
// its validation and listing query, the boundary that reports an outcome, and
// the model-facing tasks tool. The session manager runs tasks and delivers
// their outcomes; storage persists them.
package bgtask

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"time"

	"github.com/akonwi/kit/droids"
)

// BoundaryKind identifies a task outcome in conversation history.
const BoundaryKind = "task_result"

// IDPrefix starts every task ID.
const IDPrefix = "task_"

// MaxKeyBytes bounds a task key.
const MaxKeyBytes = 64

// MaxLogBytes caps one task's log.
const MaxLogBytes = 64 << 20

// MaxResultTailBytes bounds the output a result returns to the model.
const MaxResultTailBytes = 8 << 10

// MaxListedCommandBytes bounds the command a listing shows.
const MaxListedCommandBytes = 256

// Status is a task's lifecycle state.
type Status string

const (
	// StatusStarting is a task stored before its process launched.
	StatusStarting Status = "starting"
	// StatusRunning is a task whose process runs.
	StatusRunning Status = "running"
	// StatusCompleted is a task whose command exited by itself.
	StatusCompleted Status = "completed"
	// StatusTimedOut is a task Kit stopped when its timeout passed.
	StatusTimedOut Status = "timed_out"
	// StatusCancelled is a task the model or a person stopped.
	StatusCancelled Status = "cancelled"
	// StatusInterrupted is a task the server stopped or lost.
	StatusInterrupted Status = "interrupted"
)

// Settled reports whether status is terminal.
func (s Status) Settled() bool {
	switch s {
	case StatusCompleted, StatusTimedOut, StatusCancelled, StatusInterrupted:
		return true
	}
	return false
}

// CancelledBy names who cancelled a task.
type CancelledBy string

const (
	// CancelledByAgent is the session's model, through the tasks tool.
	CancelledByAgent CancelledBy = "agent"
	// CancelledByUser is a person, through a client.
	CancelledByUser CancelledBy = "user"
	// CancelledByDeletion is the deletion of the task's session.
	CancelledByDeletion CancelledBy = "deletion"
)

// Task is one background task.
type Task struct {
	ID        string
	SessionID string
	Key       string
	Command   string
	CWD       string
	// Timeout is zero when the task has none.
	Timeout     time.Duration
	Status      Status
	ExitCode    *int
	Signal      string
	CancelledBy CancelledBy
	// ErrorMessage says why a task was interrupted, when Kit knows.
	ErrorMessage string
	LogPath      string
	// Delivered reports that the session's droid durably holds the task's
	// outcome, or that no outcome is due because the model's own cancel
	// reported it.
	Delivered   bool
	StartedAt   time.Time
	CompletedAt *time.Time
}

// Succeeded reports whether the task's command exited with status 0.
func (t Task) Succeeded() bool {
	return t.Status == StatusCompleted && t.Signal == "" && t.ExitCode != nil && *t.ExitCode == 0
}

// Outcome is the listing category of a settled task, or "" for a running
// one.
func (t Task) Outcome() Outcome {
	switch t.Status {
	case StatusCompleted:
		if t.Succeeded() {
			return OutcomeSucceeded
		}
		return OutcomeFailed
	case StatusTimedOut:
		return OutcomeTimedOut
	case StatusCancelled:
		return OutcomeCancelled
	case StatusInterrupted:
		return OutcomeInterrupted
	}
	return ""
}

// Duration is how long the task ran, or has run by now.
func (t Task) Duration(now time.Time) time.Duration {
	end := now
	if t.CompletedAt != nil {
		end = *t.CompletedAt
	}
	if end.Before(t.StartedAt) {
		return 0
	}
	return end.Sub(t.StartedAt)
}

// Errors the task operations report. Each names a reason the model or a
// client can act on.
var (
	ErrInvalid     = errors.New("invalid task request")
	ErrNotFound    = errors.New("task not found")
	ErrKeyInUse    = errors.New("a running task already uses this key")
	ErrConflict    = errors.New("task id was reused with a different request")
	ErrUnavailable = errors.New("background tasks are unavailable")
)

// ValidKey reports whether key is 1–64 bytes of ASCII letters, digits, '.',
// '_', ':' or '-'.
func ValidKey(key string) bool {
	if key == "" || len(key) > MaxKeyBytes {
		return false
	}
	for i := 0; i < len(key); i++ {
		c := key[i]
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9', c == '.', c == '_', c == ':', c == '-':
		default:
			return false
		}
	}
	return true
}

// CheckKey returns an ErrInvalid error naming what is wrong with key.
func CheckKey(key string) error {
	if !ValidKey(key) {
		return fmt.Errorf("%w: a task key is 1-%d bytes of ASCII letters, digits, '.', '_', ':' or '-'", ErrInvalid, MaxKeyBytes)
	}
	return nil
}

// TaskID derives the ID of the task one tool call starts, so delivering the
// same call twice finds the same task.
func TaskID(sessionID string, call droids.ToolContext) string {
	digest := sha256.Sum256([]byte("background-task\x00" + sessionID + "\x00" + string(call.TurnID) + "\x00" + string(call.ToolCallID)))
	return IDPrefix + hex.EncodeToString(digest[:16])
}

// Selector names one task of a session for the model: by key, its most
// recent task, or by ID.
type Selector struct {
	Key string
	ID  string
}

// Check returns an ErrInvalid error unless exactly one of Key and ID is set
// and well-formed.
func (s Selector) Check() error {
	switch {
	case (s.Key == "") == (s.ID == ""):
		return fmt.Errorf("%w: give exactly one of key and id", ErrInvalid)
	case s.Key != "":
		return CheckKey(s.Key)
	case !validID(s.ID):
		return fmt.Errorf("%w: id must be a task ID", ErrInvalid)
	}
	return nil
}

// Result is a task with the end of its output.
type Result struct {
	Task Task
	// Tail is the last MaxResultTailBytes of output at most, cut at a line
	// or character boundary. It is empty for a running task.
	Tail string
	// TailShortened reports that earlier output exists.
	TailShortened bool
}

// Service is the server capability the tasks tool uses for one session.
type Service interface {
	// ListTasks returns one page of the session's tasks matching query.
	ListTasks(ctx context.Context, sessionID string, query Query) (Page, error)
	// TaskResult returns the selected task with the end of its output.
	TaskResult(ctx context.Context, sessionID string, selector Selector) (Result, error)
	// CancelTask stops the selected task while it runs and returns it once
	// it settles. call identifies the cancelling tool call, so a replay of
	// the call acts on the same task.
	CancelTask(ctx context.Context, sessionID string, call droids.ToolContext, selector Selector) (Task, error)
}

// Repository persists tasks. Implementations keep at most one task in
// StatusStarting or StatusRunning per session and key.
type Repository interface {
	// InsertBackgroundTask stores task, which must be StatusStarting. It reports
	// ErrKeyInUse when another unsettled task of the session uses its key.
	InsertBackgroundTask(ctx context.Context, task Task) error
	// MarkBackgroundTaskRunning moves a starting task to StatusRunning.
	MarkBackgroundTaskRunning(ctx context.Context, id string) error
	// SettleBackgroundTask stores settled's terminal status, exit code, signal,
	// cancellation, error, completion time and delivered flag, only while
	// the stored task is starting or running. It reports whether it did.
	SettleBackgroundTask(ctx context.Context, settled Task) (bool, error)
	// MarkBackgroundTaskDelivered sets a task's delivered flag.
	MarkBackgroundTaskDelivered(ctx context.Context, id string) error
	// BindBackgroundTaskCancelCall records callID as a tool call that
	// cancels task id, unless the call already cancels a task of the
	// session, and returns the task the call cancels. Several calls may
	// cancel one task.
	BindBackgroundTaskCancelCall(ctx context.Context, id, callID string) (Task, error)
	// BackgroundTaskCancelCalls returns the tool calls that cancel task id.
	BackgroundTaskCancelCalls(ctx context.Context, id string) ([]string, error)
	// GetBackgroundTask returns a task by ID, or ErrNotFound.
	GetBackgroundTask(ctx context.Context, id string) (Task, error)
	// BackgroundTaskByCancelCall returns the session's task callID cancelled, or
	// ErrNotFound.
	BackgroundTaskByCancelCall(ctx context.Context, sessionID, callID string) (Task, error)
	// LatestBackgroundTaskByKey returns the session's most recently started task
	// under key, or ErrNotFound.
	LatestBackgroundTaskByKey(ctx context.Context, sessionID, key string) (Task, error)
	// ListBackgroundTasks returns one page of the tasks a normalized query matches.
	ListBackgroundTasks(ctx context.Context, query Query) (Page, error)
	// UndeliveredBackgroundTasks returns the session's settled tasks whose outcomes
	// aren't delivered, oldest first.
	UndeliveredBackgroundTasks(ctx context.Context, sessionID string) ([]Task, error)
	// InterruptUnsettledBackgroundTasks settles every starting or running task as
	// StatusInterrupted at at, with message, and returns them.
	InterruptUnsettledBackgroundTasks(ctx context.Context, message string, at time.Time) ([]Task, error)
}
