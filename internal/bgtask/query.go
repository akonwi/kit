package bgtask

import (
	"encoding/base64"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/akonwi/kit/internal/identifier"
)

// DefaultPageSize is the page size of a query that doesn't set one.
const DefaultPageSize = 20

// MaxPageSize bounds one page.
const MaxPageSize = 100

// maxQueryBytes bounds a query's text filters.
const maxQueryBytes = 256

// maxFilterKeys bounds a query's key and session lists.
const maxFilterKeys = 100

// State filters tasks by whether they have settled.
type State string

const (
	// StateRunning matches starting and running tasks.
	StateRunning State = "running"
	// StateSettled matches tasks in a terminal status.
	StateSettled State = "settled"
)

// Outcome is how a settled task ended, for listing.
type Outcome string

const (
	// OutcomeSucceeded is a command that exited with status 0.
	OutcomeSucceeded Outcome = "succeeded"
	// OutcomeFailed is a command that exited with another status, or was
	// killed by a signal Kit didn't send.
	OutcomeFailed Outcome = "failed"
	// OutcomeTimedOut is a task stopped at its timeout.
	OutcomeTimedOut Outcome = "timed_out"
	// OutcomeCancelled is a task the model or a person stopped.
	OutcomeCancelled Outcome = "cancelled"
	// OutcomeInterrupted is a task the server stopped or lost.
	OutcomeInterrupted Outcome = "interrupted"
)

// Order is the start-time order of a listing.
type Order string

const (
	// OrderNewest lists the most recently started tasks first.
	OrderNewest Order = "newest"
	// OrderOldest lists the earliest started tasks first.
	OrderOldest Order = "oldest"
)

// Query selects and pages tasks. Every filter is optional, and filters
// combine with AND.
type Query struct {
	// SessionIDs limits the listing to these sessions. The tasks tool
	// always sets it to its own session; the API lists every session's tasks
	// when it is empty.
	SessionIDs []string
	Keys       []string
	KeyPrefix  string
	// Text matches a substring of the key or the command, ignoring the case
	// of ASCII letters.
	Text          string
	State         State
	Outcomes      []Outcome
	StartedAfter  *time.Time
	StartedBefore *time.Time
	SettledAfter  *time.Time
	SettledBefore *time.Time
	// Delivered, when set, matches whether a task's outcome was delivered.
	Delivered *bool
	Order     Order
	Limit     int
	Cursor    string
}

// Page is one page of a listing.
type Page struct {
	Tasks []Task
	// NextCursor continues the listing, or is empty on its last page.
	NextCursor string
}

// Normalize validates q and returns it with defaults applied. Errors wrap
// ErrInvalid and name the filter.
func (q Query) Normalize() (Query, error) {
	if len(q.SessionIDs) > maxFilterKeys {
		return Query{}, fmt.Errorf("%w: sessionIds lists more than %d sessions", ErrInvalid, maxFilterKeys)
	}
	for _, id := range q.SessionIDs {
		if !identifier.Valid(id, "session_") {
			return Query{}, fmt.Errorf("%w: sessionIds: %q is not a session ID", ErrInvalid, id)
		}
	}
	if len(q.Keys) > maxFilterKeys {
		return Query{}, fmt.Errorf("%w: keys lists more than %d keys", ErrInvalid, maxFilterKeys)
	}
	for _, key := range q.Keys {
		if !ValidKey(key) {
			return Query{}, fmt.Errorf("%w: keys: %q is not a task key", ErrInvalid, key)
		}
	}
	if q.KeyPrefix != "" && (len(q.KeyPrefix) > MaxKeyBytes || !ValidKey(q.KeyPrefix)) {
		return Query{}, fmt.Errorf("%w: keyPrefix must be the start of a task key", ErrInvalid)
	}
	if len(q.Text) > maxQueryBytes || !utf8.ValidString(q.Text) || strings.IndexByte(q.Text, 0) >= 0 {
		return Query{}, fmt.Errorf("%w: query must be UTF-8 without NUL, at most %d bytes", ErrInvalid, maxQueryBytes)
	}
	switch q.State {
	case "", StateRunning, StateSettled:
	default:
		return Query{}, fmt.Errorf("%w: state must be running or settled", ErrInvalid)
	}
	for _, outcome := range q.Outcomes {
		switch outcome {
		case OutcomeSucceeded, OutcomeFailed, OutcomeTimedOut, OutcomeCancelled, OutcomeInterrupted:
		default:
			return Query{}, fmt.Errorf("%w: outcomes: %q is not an outcome", ErrInvalid, outcome)
		}
	}
	switch q.Order {
	case "":
		q.Order = OrderNewest
	case OrderNewest, OrderOldest:
	default:
		return Query{}, fmt.Errorf("%w: order must be newest or oldest", ErrInvalid)
	}
	switch {
	case q.Limit == 0:
		q.Limit = DefaultPageSize
	case q.Limit < 0 || q.Limit > MaxPageSize:
		return Query{}, fmt.Errorf("%w: limit must be 1-%d", ErrInvalid, MaxPageSize)
	}
	if q.Cursor != "" {
		if _, err := DecodeCursor(q.Cursor); err != nil {
			return Query{}, err
		}
	}
	return q, nil
}

// Matches reports whether task passes every filter of q but the cursor.
func (q Query) Matches(task Task) bool {
	if len(q.SessionIDs) > 0 && !contains(q.SessionIDs, task.SessionID) {
		return false
	}
	if len(q.Keys) > 0 && !contains(q.Keys, task.Key) {
		return false
	}
	if q.KeyPrefix != "" && !strings.HasPrefix(task.Key, q.KeyPrefix) {
		return false
	}
	if q.Text != "" {
		needle := asciiLower(q.Text)
		if !strings.Contains(asciiLower(task.Key), needle) && !strings.Contains(asciiLower(task.Command), needle) {
			return false
		}
	}
	switch q.State {
	case StateRunning:
		if task.Status.Settled() {
			return false
		}
	case StateSettled:
		if !task.Status.Settled() {
			return false
		}
	}
	if len(q.Outcomes) > 0 {
		outcome := task.Outcome()
		found := false
		for _, candidate := range q.Outcomes {
			found = found || candidate == outcome
		}
		if !found {
			return false
		}
	}
	if q.StartedAfter != nil && !task.StartedAt.After(*q.StartedAfter) {
		return false
	}
	if q.StartedBefore != nil && !task.StartedAt.Before(*q.StartedBefore) {
		return false
	}
	if q.SettledAfter != nil && (task.CompletedAt == nil || !task.CompletedAt.After(*q.SettledAfter)) {
		return false
	}
	if q.SettledBefore != nil && (task.CompletedAt == nil || !task.CompletedAt.Before(*q.SettledBefore)) {
		return false
	}
	if q.Delivered != nil && task.Delivered != *q.Delivered {
		return false
	}
	return true
}

// asciiLower lowers ASCII letters only, as SQLite's lower() does, so
// matching in memory and in the store agree.
func asciiLower(value string) string {
	return strings.Map(func(r rune) rune {
		if r >= 'A' && r <= 'Z' {
			return r + ('a' - 'A')
		}
		return r
	}, value)
}

func contains(values []string, value string) bool {
	for _, candidate := range values {
		if candidate == value {
			return true
		}
	}
	return false
}

// Cursor is a position in a listing's order: the last task a page returned.
type Cursor struct {
	StartedAt time.Time
	ID        string
}

// EncodeCursor returns the opaque form of cursor.
func EncodeCursor(cursor Cursor) string {
	return base64.RawURLEncoding.EncodeToString([]byte(cursor.StartedAt.UTC().Format(time.RFC3339Nano) + "|" + cursor.ID))
}

// DecodeCursor parses an opaque cursor. Errors wrap ErrInvalid.
func DecodeCursor(value string) (Cursor, error) {
	raw, err := base64.RawURLEncoding.DecodeString(value)
	if err != nil {
		return Cursor{}, fmt.Errorf("%w: cursor is malformed", ErrInvalid)
	}
	at, id, found := strings.Cut(string(raw), "|")
	if !found || !validID(id) {
		return Cursor{}, fmt.Errorf("%w: cursor is malformed", ErrInvalid)
	}
	startedAt, err := time.Parse(time.RFC3339Nano, at)
	if err != nil {
		return Cursor{}, fmt.Errorf("%w: cursor is malformed", ErrInvalid)
	}
	return Cursor{StartedAt: startedAt, ID: id}, nil
}

// validID reports whether value is a task ID. Task IDs are derived from a
// digest, the same shape identifier.New produces.
func validID(value string) bool {
	return identifier.Valid(value, IDPrefix)
}

// ValidID reports whether value is a task ID.
func ValidID(value string) bool { return validID(value) }
