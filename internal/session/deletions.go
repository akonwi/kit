package session

import (
	"context"
	"errors"
	"fmt"
	"sync"

	"github.com/akonwi/kit/internal/identifier"
)

// ErrDeletionsBehind indicates that a deletion subscription fell further
// behind than the retained deletions reach. Its subscriber has missed
// deletions and must recover them some other way (ADR 0089).
var ErrDeletionsBehind = errors.New("session deletion subscription fell behind")

// retainedDeletions bounds the deletions kept for subscribers that have not
// read them yet.
const retainedDeletions = 256

// deletionLog broadcasts the IDs of persisted sessions as their registry rows
// are removed. It keeps the most recent deletions in a ring and wakes waiting
// subscribers by closing and replacing changed, so a subscriber costs no
// per-subscriber queue. Its mutex is a leaf: nothing is acquired under it.
type deletionLog struct {
	mu sync.Mutex
	// next is the sequence the next deletion gets; the ring holds the
	// deletions numbered from next-len(ring) to next-1.
	next    uint64
	ring    []string
	changed chan struct{}
	closed  bool
}

func newDeletionLog() *deletionLog {
	return &deletionLog{changed: make(chan struct{})}
}

// publish announces that sessionID's row was removed.
func (l *deletionLog) publish(sessionID string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return
	}
	if len(l.ring) == retainedDeletions {
		copy(l.ring, l.ring[1:])
		l.ring = l.ring[:len(l.ring)-1]
	}
	l.ring = append(l.ring, sessionID)
	l.next++
	close(l.changed)
	l.changed = make(chan struct{})
}

// close ends every subscription once its retained deletions are read.
func (l *deletionLog) close() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return
	}
	l.closed = true
	close(l.changed)
}

// subscribe starts a subscription at the next deletion.
func (l *deletionLog) subscribe() (*DeletionSubscription, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return nil, ErrClosed
	}
	return &DeletionSubscription{log: l, cursor: l.next}, nil
}

// DeletionSubscription reads, in order, the persisted sessions deleted after
// it started. It is used by one goroutine at a time.
type DeletionSubscription struct {
	log    *deletionLog
	cursor uint64
}

// Next returns the ID of the next deleted session. It fails with
// ErrDeletionsBehind when that deletion is no longer retained, with ErrClosed
// once the manager has shut down and every retained deletion has been read,
// and with ctx's error when ctx ends first.
func (s *DeletionSubscription) Next(ctx context.Context) (string, error) {
	for {
		l := s.log
		l.mu.Lock()
		oldest := l.next - uint64(len(l.ring))
		switch {
		case s.cursor < oldest:
			l.mu.Unlock()
			return "", ErrDeletionsBehind
		case s.cursor < l.next:
			id := l.ring[s.cursor-oldest]
			s.cursor++
			l.mu.Unlock()
			return id, nil
		case l.closed:
			l.mu.Unlock()
			return "", ErrClosed
		}
		// Captured with the cursor check, so a publish after it closes this.
		changed := l.changed
		l.mu.Unlock()
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-changed:
		}
	}
}

// SubscribeDeletions starts a subscription to the persisted sessions deleted
// from now on. A deletion is announced once, by the call whose registry
// transaction removed the session, even if its later cleanup fails.
// Temporary sessions are never announced.
func (m *Manager) SubscribeDeletions() (*DeletionSubscription, error) {
	return m.deletions.subscribe()
}

// MaxDeletionLookup bounds the session IDs one deletion lookup may name.
const MaxDeletionLookup = 256

// DeletedSessions returns, in ID order, those of sessionIDs that name a
// deleted persisted session. The answer comes from the registry's permanent
// reservation of deleted IDs, so it proves deletion: an archived, temporary,
// or unknown ID is never reported deleted.
func (m *Manager) DeletedSessions(ctx context.Context, sessionIDs []string) ([]string, error) {
	if err := m.beginOperation(); err != nil {
		return nil, err
	}
	defer m.ops.Done()
	if len(sessionIDs) > MaxDeletionLookup {
		return nil, fmt.Errorf("%w: at most %d session ids", ErrInvalidInput, MaxDeletionLookup)
	}
	unique := make([]string, 0, len(sessionIDs))
	seen := make(map[string]struct{}, len(sessionIDs))
	for _, id := range sessionIDs {
		if !identifier.Valid(id, "session_") {
			return nil, fmt.Errorf("%w: invalid session id", ErrInvalidInput)
		}
		if _, ok := seen[id]; ok {
			continue
		}
		seen[id] = struct{}{}
		unique = append(unique, id)
	}
	return m.store.DeletedSessions(ctx, unique)
}
