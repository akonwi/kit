// Package alarm lets applications opt in to durable, conversation-scoped Droid alarms.
package alarm

import (
	"context"
	"crypto/rand"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	"github.com/gofrs/flock"
	"modernc.org/sqlite"
)

const (
	maxPending         = 4096
	maxPerConversation = 64
	maxNoteBytes       = 2048
	maxInterval        = 365 * 24 * time.Hour
	deliveryTimeout    = 5 * time.Second
	retryBusy          = time.Second
	retryFailed        = 30 * time.Second
)

// ErrDelivering means cancellation lost the race against a delivery attempt.
// A failed attempt may leave the alarm pending and eligible for cancellation again.
var ErrDelivering = errors.New("droids alarm: firing is already being delivered")

// ErrConversationGone tells the scheduler the host permanently removed the
// conversation. The scheduler discards its pending alarms.
var ErrConversationGone = errors.New("droids alarm: conversation permanently unavailable")

// ErrClosed means the scheduler stopped accepting operations.
var ErrClosed = errors.New("droids alarm: scheduler closed")

// Options configures a dedicated alarm database and the host's conversation loader.
type Options struct {
	// Path is a dedicated SQLite file, not a droid conversation store. Only one
	// scheduler may open it at a time. Use the same path on restart.
	Path string
	// WithDroid calls deliver exactly once, synchronously, on the requested
	// live droid (reopening it if necessary), or returns an error. It must honor
	// cancellation, return delivery errors, and keep an admitted turn alive
	// after deliver returns. Use the host's normal conversation ownership rules.
	// Return ErrConversationGone only for a permanently unavailable conversation.
	WithDroid func(ctx context.Context, id droids.ConversationID, deliver func(*droids.Droid) error) error
	// Logger reports unexpected delivery failures. Defaults to slog.Default().
	Logger *slog.Logger
}

// Alarm describes the next occurrence of a pending alarm.
type Alarm struct {
	ID            string    `json:"id"`
	At            time.Time `json:"at"`
	RepeatSeconds int64     `json:"repeat_seconds,omitempty"`
	Note          string    `json:"note"`
}

// Scheduler owns one dispatcher. Close it before shutting down the host's droids.
type Scheduler struct {
	db        *sql.DB
	withDroid func(context.Context, droids.ConversationID, func(*droids.Droid) error) error
	logger    *slog.Logger
	wake      chan struct{}
	cancel    context.CancelFunc
	done      chan struct{}
	closeErr  error // published by closing done

	mu         sync.Mutex // orders admission before shutdown
	closed     bool
	operations sync.WaitGroup
}

const schema = `CREATE TABLE IF NOT EXISTS alarms (
 id TEXT PRIMARY KEY NOT NULL, conversation TEXT NOT NULL CHECK (length(conversation) > 0), due INTEGER NOT NULL,
 repeat_seconds INTEGER NOT NULL CHECK (repeat_seconds BETWEEN 0 AND 31536000),
 note TEXT NOT NULL CHECK (length(CAST(note AS BLOB)) BETWEEN 1 AND 2048), try_at INTEGER NOT NULL,
 delivering INTEGER NOT NULL DEFAULT 0 CHECK (delivering IN (0, 1))
);
CREATE INDEX IF NOT EXISTS alarms_conversation ON alarms(conversation, due, id);
CREATE INDEX IF NOT EXISTS alarms_try_at ON alarms(try_at, id);
UPDATE alarms SET delivering = 0 WHERE delivering != 0;`

// Open starts delivery, including of alarms left overdue by an earlier run.
// Its context bounds initialization; the returned Scheduler lives until Close.
func Open(ctx context.Context, opts Options) (*Scheduler, error) {
	if opts.Path == "" || opts.WithDroid == nil {
		return nil, errors.New("droids alarm: database path and conversation loader are required")
	}
	path, err := filepath.Abs(opts.Path)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := errors.Join(file.Chmod(0o600), file.Close()); err != nil {
		return nil, err
	}
	path, err = filepath.EvalSymlinks(path)
	if err != nil {
		return nil, err
	}
	lock := flock.New(path + ".lock")
	ok, err := lock.TryLock()
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, errors.New("droids alarm: database is already open")
	}
	uri := url.URL{Scheme: "file", Path: filepath.ToSlash(path)}
	conn, err := sqlite.NewConnector(uri.String())
	if err != nil {
		return nil, errors.Join(err, lock.Close())
	}
	db := sql.OpenDB(conn)
	db.SetMaxOpenConns(1)
	if _, err := db.ExecContext(ctx, schema); err != nil {
		return nil, errors.Join(fmt.Errorf("droids alarm: initialize database: %w", err), db.Close(), lock.Close())
	}
	if opts.Logger == nil {
		opts.Logger = slog.Default()
	}
	runCtx, cancel := context.WithCancel(context.WithoutCancel(ctx))
	s := &Scheduler{db: db, withDroid: opts.WithDroid, logger: opts.Logger, wake: make(chan struct{}, 1), cancel: cancel, done: make(chan struct{})}
	go func() {
		defer close(s.done)
		s.run(runCtx)
		s.operations.Wait()
		s.closeErr = errors.Join(db.Close(), lock.Close())
	}()
	return s, nil
}

// Close stops delivery and releases the database. If ctx expires, cleanup
// continues and a later Close can wait for it. Calls admitted before Close may
// finish, and their alarms remain on disk for reopening. Do not call it from WithDroid.
func (s *Scheduler) Close(ctx context.Context) error {
	s.mu.Lock()
	s.closed = true
	s.mu.Unlock()
	s.cancel()
	select {
	case <-s.done:
		return s.closeErr
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Schedule records an alarm for conversation. Past due times are eligible
// immediately. Repeat is zero for one-shot alarms or a whole-second interval
// up to one year. Scheduled times are rounded up to millisecond precision.
func (s *Scheduler) Schedule(ctx context.Context, conversation droids.ConversationID, at time.Time, repeat time.Duration, note string) (Alarm, error) {
	if !validConversation(conversation) {
		return Alarm{}, errors.New("droids alarm: invalid conversation ID")
	}
	if at.IsZero() || at.Year() < 1 || at.Year() >= 9999 || repeat < 0 || repeat > maxInterval || repeat%time.Second != 0 {
		return Alarm{}, errors.New("droids alarm: invalid alarm time or repeat interval")
	}
	if !validNote(note) {
		return Alarm{}, fmt.Errorf("droids alarm: note must contain 1 to %d bytes of text", maxNoteBytes)
	}
	if !s.beginOperation() {
		return Alarm{}, ErrClosed
	}
	defer s.operations.Done()
	if at.Nanosecond()%int(time.Millisecond) != 0 {
		at = at.Add(time.Millisecond - time.Duration(at.Nanosecond())%time.Millisecond)
	}
	a := Alarm{ID: "alarm_" + rand.Text(), At: at.UTC(), RepeatSeconds: int64(repeat / time.Second), Note: note}
	result, err := s.db.ExecContext(ctx, `INSERT INTO alarms(id, conversation, due, repeat_seconds, note, try_at)
 SELECT ?, ?, ?, ?, ?, ? WHERE (SELECT count(*) FROM alarms) < ?
 AND (SELECT count(*) FROM alarms WHERE conversation = ?) < ?`,
		a.ID, conversation, at.UnixMilli(), a.RepeatSeconds, note, at.UnixMilli(), maxPending, conversation, maxPerConversation)
	if err != nil {
		return Alarm{}, err
	}
	if n, err := result.RowsAffected(); err != nil {
		return Alarm{}, err
	} else if n == 0 {
		return Alarm{}, errors.New("droids alarm: pending alarm limit reached")
	}
	s.signal()
	return a, nil
}

// List returns pending alarms for conversation, earliest first.
func (s *Scheduler) List(ctx context.Context, conversation droids.ConversationID) ([]Alarm, error) {
	if !s.beginOperation() {
		return nil, ErrClosed
	}
	defer s.operations.Done()
	rows, err := s.db.QueryContext(ctx, `SELECT id, due, repeat_seconds, note FROM alarms WHERE conversation = ? ORDER BY due, id`, conversation)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	alarms := []Alarm{}
	for rows.Next() {
		var a Alarm
		var due int64
		if err := rows.Scan(&a.ID, &due, &a.RepeatSeconds, &a.Note); err != nil {
			return nil, err
		}
		a.At = time.UnixMilli(due).UTC()
		alarms = append(alarms, a)
	}
	return alarms, rows.Err()
}

// Cancel removes a pending alarm owned by conversation. It returns false for
// missing alarms, including IDs owned by another conversation.
func (s *Scheduler) Cancel(ctx context.Context, conversation droids.ConversationID, id string) (bool, error) {
	if !s.beginOperation() {
		return false, ErrClosed
	}
	defer s.operations.Done()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	var delivering bool
	err = tx.QueryRowContext(ctx, `SELECT delivering FROM alarms WHERE id = ? AND conversation = ?`, id, conversation).Scan(&delivering)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if delivering {
		return false, ErrDelivering
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM alarms WHERE id = ?`, id); err != nil {
		return false, err
	}
	if err := tx.Commit(); err != nil {
		return false, err
	}
	s.signal()
	return true, nil
}

func validConversation(id droids.ConversationID) bool {
	return id != "" && utf8.ValidString(string(id)) && !strings.ContainsRune(string(id), 0)
}

func validNote(note string) bool {
	return strings.TrimSpace(note) != "" && len(note) <= maxNoteBytes && utf8.ValidString(note) && !strings.ContainsRune(note, 0)
}

func (s *Scheduler) beginOperation() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return false
	}
	s.operations.Add(1)
	return true
}

func (s *Scheduler) signal() {
	select {
	case s.wake <- struct{}{}:
	default:
	}
}
