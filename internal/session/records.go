package session

import (
	"context"
	"errors"
	"fmt"
	"time"
)

// ErrNotFound identifies missing persisted session or transient harness state.
var ErrNotFound = errors.New("session record not found")

// ErrConfigurationConflict identifies a stale expected configuration revision.
var ErrConfigurationConflict = errors.New("session configuration revision conflict")

// ConfigurationConflictError reports the expected and authoritative revisions.
type ConfigurationConflictError struct {
	Expected uint64
	Actual   uint64
}

func (err *ConfigurationConflictError) Error() string {
	return fmt.Sprintf("%v: expected %d, actual %d", ErrConfigurationConflict, err.Expected, err.Actual)
}

func (*ConfigurationConflictError) Unwrap() error { return ErrConfigurationConflict }

// SessionRecord is Kit's persisted session registry entry.
type SessionRecord struct {
	ID                    string
	CWD                   string
	Name                  string
	Persistent            bool
	ParentSessionID       string
	ParentSessionName     string // projected from the parent registry row; not persisted on the child
	ScratchpadOwnerID     string
	ModelProvider         string
	ModelID               string
	ThinkingLevel         string
	ConfigurationRevision uint64
	DroidInitializedAt    *time.Time
	CreatedAt             time.Time
	UpdatedAt             time.Time
	ArchivedAt            *time.Time
}

// NewSession contains metadata required to create a persisted session.
type NewSession struct {
	ID                 string
	CWD                string
	Name               string
	Persistent         bool
	ParentSessionID    string
	ScratchpadOwnerID  string
	ModelProvider      string
	ModelID            string
	ThinkingLevel      string
	DroidInitializedAt *time.Time
}

// RunStatus is the renderer-neutral state of an in-memory droid turn handle.
type RunStatus string

const (
	RunStatusQueued      RunStatus = "queued"
	RunStatusRunning     RunStatus = "running"
	RunStatusCompleted   RunStatus = "completed"
	RunStatusFailed      RunStatus = "failed"
	RunStatusAborted     RunStatus = "aborted"
	RunStatusInterrupted RunStatus = "interrupted"
)

// RunProjection is a transient projection of one droid turn.
type RunProjection struct {
	ID        string
	SessionID string
	TurnID    string
	Status    RunStatus
	Error     string
	// CompactionFailure is set on a run that failed because its context
	// could not be compacted.
	CompactionFailure CompactionFailureReason
}

// ConfigurationUpdate is one atomic exact model and thinking change guarded by
// the configuration revision observed by the client.
type ConfigurationUpdate struct {
	SessionID        string
	ExpectedRevision uint64
	ModelProvider    string
	ModelID          string
	ThinkingLevel    string
}

// CWDMutation is an idempotent durable session workspace change.
type CWDMutation struct {
	ID          string
	SessionID   string
	TargetPath  string
	PreviousCWD string
	CWD         string
	Changed     bool
}

// BashHistoryPage is one newest-first page of session-owned direct shell history.
type BashHistoryPage struct {
	Entries []BashExecution
	Cursor  uint64
	HasMore bool
}

// BashHistoryRepository is the optional session-owned persistence port for direct shell history.
type BashHistoryRepository interface {
	AppendBashHistory(context.Context, BashHistoryEntry) error
	ListBashHistory(context.Context, string) ([]BashExecution, error)
	BashHistoryPage(context.Context, string, uint64, int) ([]BashExecution, bool, error)
	// RecentUnrecordedBashHistory returns, newest first, at most limit settled
	// executions the transcript doesn't record (excluded from context or
	// interrupted) that started no earlier than since.
	RecentUnrecordedBashHistory(ctx context.Context, sessionID string, since time.Time, limit int) ([]BashExecution, error)
	// MarkBashHistoryInterrupted records that a settled execution never
	// joined the conversation, keeping its output.
	MarkBashHistoryInterrupted(ctx context.Context, sessionID, executionID, message string) error
}

// Repository is the persistence port for Kit's session registry. DeleteSession
// permanently removes registry-owned records and atomically records the external
// stores that must be removed before deletion cleanup can be completed. It
// reports whether its own transaction removed the session's row: repeating the
// deletion of an ID whose row is already gone succeeds without removing it. Conversation
// turns, executions, messages, and events belong to each session's droid Store.
type Repository interface {
	CreateSession(context.Context, NewSession) (SessionRecord, error)
	GetSessionCWDMutation(context.Context, string, string) (CWDMutation, error)
	ApplySessionCWDMutation(context.Context, CWDMutation) (SessionRecord, CWDMutation, error)
	UpdateSessionConfiguration(context.Context, ConfigurationUpdate) (SessionRecord, error)
	RenameSession(context.Context, string, string) (SessionRecord, error)
	TouchSession(context.Context, string, time.Time) error
	ArchiveSession(context.Context, string, time.Time) error
	DeleteSession(context.Context, string) (bool, error)
	CompleteSessionDeletion(context.Context, string) error
	ListSessionDeletionArtifacts(context.Context, string) ([]string, error)
	// DeletedSessions returns those of the IDs that name a deleted session.
	DeletedSessions(context.Context, []string) ([]string, error)
	GetSession(context.Context, string) (SessionRecord, error)
	ListSessions(context.Context, string) ([]SessionRecord, error)
	MarkDroidInitialized(context.Context, string, time.Time) error
}
